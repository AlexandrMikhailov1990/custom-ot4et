import Foundation

// MARK: - DJI DUML-over-BLE протокол (без DJI Mobile SDK и регистрации разработчика)
//
// Реверс-инжиниринг протокола DJI Mimo, выполненный сообществом
// (osmo-live / node-osmo / lib-osmo-ble): камера Osmo Pocket 3 и Osmo Action 3/4/5/6
// принимает BLE-команды DUML, после чего сама выходит в указанную Wi-Fi сеть
// и начинает RTMP-трансляцию напрямую на заданный сервер. Телефон в медиа-тракте
// не участвует — он только пульт сопряжения/старта по BLE.
//
// Swift-переписывание фрейминга и команд по открытым исследованиям
// (KevinCowleys/osmo-live, MIT; yigitkonur/lib-osmo-ble).
// Протокол неподдерживаемый DJI: может меняться в прошивках.
//
// Wire-формат DUML:
// [0x55][len][ver=0x04][crc8][target:2 LE][seq:2][flags][cmdSet][cmdId][payload][crc16:2 LE]
// Длина включает заголовок и CRC16: total = 13 + payload. Байты seq устройство
// эхо'ит в ответе — по ним сопоставляем ответ с командой.

enum DUML {
    static let magic: UInt8 = 0x55
    static let version: UInt8 = 0x04
    static let headerSize = 11 // magic..cmdId включительно
    static let trailerSize = 2 // CRC16

    // CRC8: reflected, poly 0x31 (reflected 0x8C), начальное значение алгоритма 0x77.
    // CRC16: reflected, poly 0x1021 (reflected 0x8408), начальное значение 0x3692.
    // (Таблицы строятся точно так же, как в проверенной Go-реализации osmo-live.)
    private static let crc8Table: [UInt8] = buildCRC8Table()
    private static let crc16Table: [UInt16] = buildCRC16Table()

    static func crc8(_ bytes: [UInt8]) -> UInt8 {
        var crc: UInt8 = 0x77
        for byte in bytes {
            crc = crc8Table[Int(crc ^ byte)]
        }
        return crc
    }

    static func crc16(_ bytes: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0x3692
        for byte in bytes {
            crc = (crc >> 8) ^ crc16Table[Int((crc ^ UInt16(byte)) & 0xFF)]
        }
        return crc
    }

    private static func buildCRC8Table() -> [UInt8] {
        (0..<256).map { index in
            var crc = UInt8(index)
            for _ in 0..<8 {
                if crc & 1 != 0 {
                    crc = (crc >> 1) ^ 0x8C
                } else {
                    crc >>= 1
                }
            }
            return crc
        }
    }

    private static func buildCRC16Table() -> [UInt16] {
        (0..<256).map { index in
            var crc = UInt16(index)
            for _ in 0..<8 {
                if crc & 1 != 0 {
                    crc = (crc >> 1) ^ 0x8408
                } else {
                    crc >>= 1
                }
            }
            return crc
        }
    }
}

/// Один DUML-пакет.
struct DUMLPacket {
    /// sender | (receiver << 8). App(0x02) → Wi-Fi(0x07) = 0x0702, App → стриминг(0x08) = 0x0802.
    var target: UInt16
    /// Идентификатор последовательности (фиксированные значения команд — устройство их эхо'ит).
    var sequence: UInt16
    var flags: UInt8 // 0x40 запрос, 0xC0 ответ, 0x00 уведомление
    var cmdSet: UInt8
    var cmdID: UInt8
    var payload: [UInt8]

    /// Байты seq в wire-порядке (LE) — для сопоставления ответов.
    var sequenceBytes: [UInt8] {
        [UInt8(sequence & 0xFF), UInt8((sequence >> 8) & 0xFF)]
    }

    func encoded() -> Data {
        let totalLength = DUML.headerSize + DUML.trailerSize + payload.count
        var bytes: [UInt8] = []
        bytes.reserveCapacity(totalLength)
        bytes.append(DUML.magic)
        bytes.append(UInt8(totalLength & 0xFF))
        bytes.append(UInt8(Int(DUML.version) | (((totalLength >> 8) << 2) & 0x3C)))
        bytes.append(DUML.crc8(bytes))
        bytes.append(contentsOf: [UInt8(target & 0xFF), UInt8((target >> 8) & 0xFF)])
        bytes.append(contentsOf: sequenceBytes)
        bytes.append(flags)
        bytes.append(cmdSet)
        bytes.append(cmdID)
        bytes.append(contentsOf: payload)
        let crc = DUML.crc16(bytes)
        bytes.append(UInt8(crc & 0xFF))
        bytes.append(UInt8((crc >> 8) & 0xFF))
        return Data(bytes)
    }

    /// Разобрать один пакет из начала буфера. Возвращает пакет и число потреблённых байтов.
    /// nil — данных не хватает или пакет битый (CRC/магия не совпали; вызывающий сдвигает на 1 байт).
    static func parse(_ buffer: [UInt8]) -> (packet: DUMLPacket, consumed: Int)? {
        guard buffer.count >= DUML.headerSize + DUML.trailerSize else { return nil }
        guard buffer[0] == DUML.magic else { return nil }
        let length = Int(buffer[1]) | (Int(buffer[2] & 0x03) << 8)
        guard length >= DUML.headerSize + DUML.trailerSize, buffer.count >= length else { return nil }

        let packetBytes = Array(buffer.prefix(length))
        let expectedCRC = DUML.crc16(Array(packetBytes.dropLast(DUML.trailerSize)))
        let wireCRC = UInt16(packetBytes[length - 2]) | UInt16(packetBytes[length - 1]) << 8
        guard expectedCRC == wireCRC else { return nil }

        let packet = DUMLPacket(
            target: UInt16(packetBytes[4]) | UInt16(packetBytes[5]) << 8,
            sequence: UInt16(packetBytes[6]) | UInt16(packetBytes[7]) << 8,
            flags: packetBytes[8],
            cmdSet: packetBytes[9],
            cmdID: packetBytes[10],
            payload: Array(packetBytes[DUML.headerSize..<(length - DUML.trailerSize)]))
        return (packet, length)
    }

    /// Совпадает ли этот (ответный) пакет с ожидаемым запросом: по seq-байтам
    /// устройства или по паре cmdSet/cmdID с флагом ответа 0xC0.
    func matches(sequence: UInt16, cmdSet expectedSet: UInt8, cmdID expectedID: UInt8) -> Bool {
        let expectedBytes = [UInt8(sequence & 0xFF), UInt8((sequence >> 8) & 0xFF)]
        if sequenceBytes == expectedBytes { return true }
        return cmdSet == expectedSet && cmdID == expectedID && flags == 0xC0
    }
}

// MARK: - Команды сопряжения и стрима (значения seq — как в проверенных реализациях)

enum DJICommands {
    static let targetWiFi: UInt16 = 0x0702 // App → Wi-Fi
    static let targetStreaming: UInt16 = 0x0802 // App → DM36x (транскодер)
    static let targetCamera: UInt16 = 0x0102 // App → Camera

    /// Начальный handshake сопряжения: фиксированный идентификатор и PIN «love», установленные реверс-инжинирингом.
    static func pairing() -> DUMLPacket {
        var payload: [UInt8] = [0x20]
        payload.append(contentsOf: [UInt8]("284ae5b8d76b3375a04a6417ad71bea3".utf8))
        payload.append(0x04)
        payload.append(contentsOf: [UInt8]("love".utf8))
        return DUMLPacket(target: targetWiFi, sequence: 0x8092, flags: 0x40,
                          cmdSet: 0x07, cmdID: 0x45, payload: payload)
    }

    /// Остановить текущий стрим / сбросить состояние перед стартом (lastByte: 0x02 — stop).
    static func stopStreaming() -> DUMLPacket {
        DUMLPacket(target: targetStreaming, sequence: 0xEAC8, flags: 0x40,
                   cmdSet: 0x02, cmdID: 0x8E,
                   payload: [0x01, 0x01, 0x1A, 0x00, 0x01, 0x02])
    }

    /// Фактический старт стрима: та же команда 0x02/0x8E, что и stop, но последний байт payload = 0x01 (у stop — 0x02).
    /// На Pocket 3 предыдущая команда 0x08/0x78 лишь сохраняет RTMP URL и параметры:
    /// RTMP-сокет камера открывает только после этого start-подтверждения, иначе остаётся
    /// в состоянии «подготовка к трансляции» и на сервере ничего не появляется.
    static func startStreaming() -> DUMLPacket {
        DUMLPacket(target: targetStreaming, sequence: 0xEAC9, flags: 0x40,
                   cmdSet: 0x02, cmdID: 0x8E,
                   payload: [0x01, 0x01, 0x1A, 0x00, 0x01, 0x01])
    }

    /// Подготовка к трансляции (PrepareToLiveStream).
    static func preparing() -> DUMLPacket {
        DUMLPacket(target: targetStreaming, sequence: 0x8C12, flags: 0x40,
                   cmdSet: 0x02, cmdID: 0xE1, payload: [0x1A])
    }

    /// Передать камере SSID/пароль Wi-Fi — камера выйдет в эту сеть (нужен интернет до RTMP-сервера).
    static func wifiConnect(ssid: String, password: String) -> DUMLPacket {
        let ssidBytes = [UInt8](ssid.utf8)
        let passwordBytes = [UInt8](password.utf8)
        var payload: [UInt8] = [UInt8(min(255, ssidBytes.count))]
        payload.append(contentsOf: ssidBytes)
        payload.append(UInt8(min(255, passwordBytes.count)))
        payload.append(contentsOf: passwordBytes)
        return DUMLPacket(target: targetWiFi, sequence: 0x8C19, flags: 0x40,
                          cmdSet: 0x07, cmdID: 0x47, payload: payload)
    }

    /// Стабилизация изображения (только модели, которым нужен configure-шаг: Action 4/5/6).
    /// mode: 0 = выкл, 1 = RS, 2 = HS.
    static func configureStabilization(mode: UInt8 = 1) -> DUMLPacket {
        DUMLPacket(target: targetCamera, sequence: 0x8C2D, flags: 0x40,
                   cmdSet: 0x02, cmdID: 0x8E,
                   payload: [0x01, 0x01, 0x08, 0x00, 0x01, mode])
    }

    /// Запуск RTMP-трансляции прямо с камеры на заданный URL (включая stream key).
    static func rtmpStart(url: String, resolution: DJIStreamResolution, fps: DJIStreamFPS, bitrateKbps: Int) -> DUMLPacket {
        let urlBytes = [UInt8](url.utf8)
        var payload: [UInt8] = [0x00, 0x2E, 0x00, resolution.rawValue]
        let bitrate = bitrateKbps <= 0 ? 6000 : bitrateKbps
        payload.append(UInt8(bitrate & 0xFF))
        payload.append(UInt8((bitrate >> 8) & 0xFF))
        payload.append(contentsOf: [0x02, 0x00, fps.rawValue, 0x00, 0x00, 0x00])
        payload.append(UInt8(min(255, urlBytes.count)))
        payload.append(0x00)
        payload.append(contentsOf: urlBytes)
        return DUMLPacket(target: targetStreaming, sequence: 0x8C2C, flags: 0x40,
                          cmdSet: 0x08, cmdID: 0x78, payload: payload)
    }
}

enum DJIStreamResolution: UInt8 {
    case p480 = 0x47
    case p720 = 0x04
    case p1080 = 0x0A

    init(preset: QualityPreset) {
        if preset.height >= 1080 { self = .p1080 }
        else if preset.height >= 720 { self = .p720 }
        else { self = .p480 }
    }
}

enum DJIStreamFPS: UInt8 {
    case fps25 = 0x02
    case fps30 = 0x03

    init(preset: QualityPreset) {
        self = preset.fps <= 25 ? .fps25 : .fps30
    }
}

// MARK: - Определение модели камеры по BLE advertisement

enum DJIModelIdentifier {
    /// Manufacturer Data DJI: company 0x08AA (байты AA 08), модель — байт с индексом 2.
    static func modelName(manufacturerData: Data) -> String? {
        let bytes = [UInt8](manufacturerData)
        guard bytes.count >= 4, bytes[0] == 0xAA, bytes[1] == 0x08 else { return nil }
        switch bytes[2] {
        case 0x12: return "Osmo Action 3"
        case 0x14: return "Osmo Action 4"
        case 0x15: return "Osmo Action 5 Pro"
        case 0x18: return "Osmo Action 6"
        case 0x20: return "Osmo Pocket 3"
        default: return nil
        }
    }

    /// Запасное определение по имени устройства (если advertisement без manufacturer data).
    static func modelName(deviceName: String) -> String? {
        let lowered = deviceName.lowercased()
        if lowered.contains("pocket 3") || lowered.contains("pocket3") { return "Osmo Pocket 3" }
        if lowered.contains("action 5") || lowered.contains("action5") { return "Osmo Action 5 Pro" }
        if lowered.contains("action 4") || lowered.contains("action4") { return "Osmo Action 4" }
        if lowered.contains("action 3") || lowered.contains("action3") { return "Osmo Action 3" }
        if lowered.contains("action 6") || lowered.contains("action6") { return "Osmo Action 6" }
        if lowered.contains("osmo") || lowered.contains("dji") { return deviceName }
        return nil
    }

    /// Модели, которым после RTMP-команды 0x08/0x78 нужен отдельный start-шаг:
    /// без него Pocket 3 подтверждает приём URL, но RTMP-соединение не открывает.
    static func needsStartConfirmationStep(modelName: String?) -> Bool {
        guard let modelName else { return false }
        // Любой Pocket: имя может прийти из BLE advertisement в разном регистре/записи.
        return modelName.lowercased().contains("pocket")
    }

    /// Модели, которым после Wi-Fi шага нужен configure-шаг стабилизации.
    static func needsConfigureStep(modelName: String?) -> Bool {
        guard let modelName else { return false }
        let lowered = modelName.lowercased()
        return lowered.contains("action 4") || lowered.contains("action4")
            || lowered.contains("action 5") || lowered.contains("action5")
            || lowered.contains("action 6") || lowered.contains("action6")
    }
}

/// Найденное по BLE устройство DJI (для UI выбора и подключения).
struct DJIDeviceInfo: Identifiable, Equatable {
    let id: UUID // peripheral.identifier
    let name: String
    let model: String
    let rssi: Int
}
