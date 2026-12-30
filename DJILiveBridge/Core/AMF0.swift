import Foundation

// MARK: - AMF0 (кодирование/декодирование команд RTMP)
//
// Реализованы типы, нужные для RTMP publish-handshake:
// number, boolean, string, long string, null, undefined, object,
// ECMA array, strict array. Дата/типизированные объекты не поддерживаются
// (серверы ingest их в ответах не используют).

enum AMF0Value {
    case number(Double)
    case boolean(Bool)
    case string(String)
    case longString(String)
    case null
    case undefined
    case object([(String, AMF0Value)])
    case ecmaArray([(String, AMF0Value)])
    case strictArray([AMF0Value])

    var stringValue: String? {
        switch self {
        case .string(let value), .longString(let value): return value
        default: return nil
        }
    }

    var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    /// Значение по ключу для object/ecmaArray.
    func value(forKey key: String) -> AMF0Value? {
        switch self {
        case .object(let pairs), .ecmaArray(let pairs):
            return pairs.first { $0.0 == key }?.1
        default:
            return nil
        }
    }

    func encoded() -> Data {
        var data = Data()
        switch self {
        case .number(let value):
            data.append(0x00)
            data.append(contentsOf: value.bitPattern.bigEndian.dataBytes)
        case .boolean(let value):
            data.append(contentsOf: [0x01, value ? 1 : 0])
        case .string(let value):
            let bytes = [UInt8](value.utf8)
            if bytes.count <= Int(UInt16.max) {
                data.append(0x02)
                data.append(contentsOf: UInt16(bytes.count).bigEndian.dataBytes)
                data.append(contentsOf: bytes)
            } else {
                data.append(0x0C)
                data.append(contentsOf: UInt32(bytes.count).bigEndian.dataBytes)
                data.append(contentsOf: bytes)
            }
        case .longString(let value):
            let bytes = [UInt8](value.utf8)
            data.append(0x0C)
            data.append(contentsOf: UInt32(bytes.count).bigEndian.dataBytes)
            data.append(contentsOf: bytes)
        case .null:
            data.append(0x05)
        case .undefined:
            data.append(0x06)
        case .object(let pairs):
            data.append(0x03)
            data.append(Self.encodeKeyValuePairs(pairs))
        case .ecmaArray(let pairs):
            data.append(0x08)
            data.append(contentsOf: UInt32(pairs.count).bigEndian.dataBytes)
            data.append(Self.encodeKeyValuePairs(pairs))
        case .strictArray(let values):
            data.append(0x0A)
            data.append(contentsOf: UInt32(values.count).bigEndian.dataBytes)
            for value in values {
                data.append(value.encoded())
            }
        }
        return data
    }

    private static func encodeKeyValuePairs(_ pairs: [(String, AMF0Value)]) -> Data {
        var data = Data()
        for (key, value) in pairs {
            let keyBytes = [UInt8](key.utf8)
            data.append(contentsOf: UInt16(keyBytes.count).bigEndian.dataBytes)
            data.append(contentsOf: keyBytes)
            data.append(value.encoded())
        }
        // Терминатор объекта: пустой ключ + маркер 0x09.
        data.append(contentsOf: [0x00, 0x00, 0x09])
        return data
    }

    /// Команда вида ["connect", 0, {...}].
    static func encodeCommand(name: String, transaction: Double, args: [AMF0Value]) -> Data {
        var data = Data()
        data.append(AMF0Value.string(name).encoded())
        data.append(AMF0Value.number(transaction).encoded())
        for arg in args {
            data.append(arg.encoded())
        }
        return data
    }
}

private extension FixedWidthInteger {
    /// Сырые байты значения в машинном порядке. Big-endian даёт `.bigEndian`
    /// у вызывающих мест; сам хелпер НЕ свопает (иначе двойной swap → LE вместо BE,
    /// и сервер читал длины ключей AMF наоборот — напр. 768 вместо 3 — и закрывал соединение).
    var dataBytes: [UInt8] {
        var value = self
        return withUnsafeBytes(of: &value) { Array($0) }
    }
}

// MARK: - Декодер

enum AMF0Decoder {
    /// Декодирует одно значение начиная с `offset`. Возвращает значение и
    /// смещение следующего байта после него, либо nil при битых данных.
    static func decode(_ data: Data, offset: Int = 0) -> (value: AMF0Value, nextOffset: Int)? {
        let bytes = [UInt8](data)
        var position = offset

        func readUInt16BE() -> UInt16? {
            guard position + 2 <= bytes.count else { return nil }
            defer { position += 2 }
            return UInt16(bytes[position]) << 8 | UInt16(bytes[position + 1])
        }
        func readUInt32BE() -> UInt32? {
            guard position + 4 <= bytes.count else { return nil }
            defer { position += 4 }
            return UInt32(bytes[position]) << 24
                | UInt32(bytes[position + 1]) << 16
                | UInt32(bytes[position + 2]) << 8
                | UInt32(bytes[position + 3])
        }
        func readDoubleBE() -> Double? {
            guard position + 8 <= bytes.count else { return nil }
            var raw: UInt64 = 0
            for index in 0..<8 {
                raw = raw << 8 | UInt64(bytes[position + index])
            }
            position += 8
            return Double(bitPattern: raw)
        }
        func readString(length: Int) -> String? {
            guard position + length <= bytes.count else { return nil }
            defer { position += length }
            return String(bytes: bytes[position..<(position + length)], encoding: .utf8)
        }

        guard position < bytes.count else { return nil }
        let marker = bytes[position]
        position += 1

        switch marker {
        case 0x00: // number
            guard let value = readDoubleBE() else { return nil }
            return (.number(value), position)
        case 0x01: // boolean
            guard position < bytes.count else { return nil }
            let value = bytes[position] != 0
            position += 1
            return (.boolean(value), position)
        case 0x02: // string
            guard let length = readUInt16BE(), let value = readString(length: Int(length)) else { return nil }
            return (.string(value), position)
        case 0x0C: // long string
            guard let length = readUInt32BE(), let value = readString(length: Int(length)) else { return nil }
            return (.longString(value), position)
        case 0x05:
            return (.null, position)
        case 0x06:
            return (.undefined, position)
        case 0x03, 0x08: // object / ECMA array
            let isECMA = marker == 0x08
            if isECMA {
                guard readUInt32BE() != nil else { return nil } // заявленное число пар
            }
            var pairs: [(String, AMF0Value)] = []
            while true {
                guard let keyLength = readUInt16BE() else { return nil }
                guard let key = readString(length: Int(keyLength)) else { return nil }
                if keyLength == 0 {
                    guard position < bytes.count, bytes[position] == 0x09 else { return nil }
                    position += 1
                    break
                }
                guard let decoded = decode(Data(bytes), offset: position) else { return nil }
                position = decoded.nextOffset
                pairs.append((key, decoded.value))
            }
            return (isECMA ? .ecmaArray(pairs) : .object(pairs), position)
        case 0x0A: // strict array
            guard let count = readUInt32BE() else { return nil }
            var values: [AMF0Value] = []
            values.reserveCapacity(Int(min(count, 1024)))
            for _ in 0..<count {
                guard let decoded = decode(Data(bytes), offset: position) else { return nil }
                position = decoded.nextOffset
                values.append(decoded.value)
            }
            return (.strictArray(values), position)
        case 0x0B: // date: double + int16 — для команд не нужна, пропускаем
            guard readDoubleBE() != nil, position + 2 <= bytes.count else { return nil }
            position += 2
            return (.null, position)
        default:
            return nil
        }
    }

    /// Декодирует все значения подряд (тело команды RTMP).
    static func decodeAll(_ data: Data) -> [AMF0Value] {
        var values: [AMF0Value] = []
        var offset = 0
        while offset < data.count {
            guard let decoded = decode(data, offset: offset) else { break }
            values.append(decoded.value)
            offset = decoded.nextOffset
        }
        return values
    }
}

// MARK: - Маленькие хелперы байтов (используются RTMP-клиентом)

extension UInt16 {
    var bigEndianAMFBytes: [UInt8] {
        [UInt8(highByte), UInt8(lowByte)]
    }
    var highByte: UInt16 { (self >> 8) & 0xFF }
    var lowByte: UInt16 { self & 0xFF }
}

extension UInt32 {
    var bigEndianAMFBytes: [UInt8] {
        [UInt8((self >> 24) & 0xFF), UInt8((self >> 16) & 0xFF),
         UInt8((self >> 8) & 0xFF), UInt8(self & 0xFF)]
    }
}

extension Data {
    /// Первые 4 байта как UInt32 big-endian (или 0, если данных меньше).
    var uint32BigEndian: UInt32 {
        guard count >= 4 else { return 0 }
        return UInt32(self[startIndex]) << 24
            | UInt32(self[index(startIndex, offsetBy: 1)]) << 16
            | UInt32(self[index(startIndex, offsetBy: 2)]) << 8
            | UInt32(self[index(startIndex, offsetBy: 3)])
    }
}
