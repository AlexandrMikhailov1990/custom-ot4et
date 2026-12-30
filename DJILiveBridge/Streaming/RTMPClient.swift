import Foundation
import Network

/// RTMP/RTMPS publish-клиент на Network.framework (F-05, F-07).
///
/// Протокол: C0/C1 → S0/S1/S2 → C2 → window ack + set chunk size →
/// `connect` → `createStream` → `publish` → медиа-чанки (fmt0/fmt3).
/// RTMPS: тот же код поверх NWProtocolTLS (собственный TLS-транспорт,
/// так как DJI LiveStreamManager RTMPS не поддерживает — ТЗ §1.3).
///
/// Вся изменяемая логика сконцентрирована на приватной serial-очереди `queue`;
/// колбэки NWConnection приходят на неё же (start(queue:)).
final class RTMPClient {
    typealias StateHandler = (DestinationRuntimeState) -> Void

    let destinationID: UUID
    let label: String
    let publishURL: URL

    var onStateChange: StateHandler?
    /// Вызывается, когда клиент дошёл до состояния publishing (на `queue`):
    /// сессия в этот момент досылает теги конфигурации (видео/аудио).
    var onPublishReady: ((RTMPClient) -> Void)?

    private(set) var state: DestinationRuntimeState = .idle {
        didSet { onStateChange?(state) }
    }
    var isPublishing: Bool { state == .publishing }

    // MARK: Внутренняя машина состояний протокола

    private enum Phase {
        case idle, tcpConnecting, handshakeReceive, connectSent, createStreamSent, publishSent, publishing
    }

    private let queue = DispatchQueue(label: "rtmp.client", qos: .userInitiated)
    private var phase: Phase = .idle
    private var connection: NWConnection?
    private var receiveBuffer = Data()
    private var inboundChunkSize = 128
    private let outboundChunkSize = 4096
    private var inboundStreams: [UInt32: InboundStreamState] = [:]
    private var currentChunk: (csid: UInt32, remaining: Int)?
    private var loggedFirstServerChunk = false
    private var streamID: UInt32 = 0
    private var appName = ""
    private var streamKey = ""

    private var shouldReconnect = false
    private var pausedByUser = false
    private var reconnectAttempt = 0
    private var generation = 0
    private var backoff = BackoffPolicy(maxAttempts: 5) // ТЗ 5.2

    private var connectWatchdog: DispatchWorkItem?
    private var publishWatchdog: DispatchWorkItem?

    private let statsLock = NSLock()
    private var bytesSentWindow = 0

    init(destinationID: UUID, label: String, publishURL: URL) {
        self.destinationID = destinationID
        self.label = label
        self.publishURL = publishURL
    }

    // MARK: Публичный API (безопасно вызывать с любой очереди)

    func connect() {
        queue.async { [weak self] in
            guard let self else { return }
            shouldReconnect = true
            pausedByUser = false
            reconnectAttempt = 0
            publishURLComponents()
            startConnectionLocked()
        }
    }

    func disconnect() {
        queue.async { [weak self] in
            guard let self else { return }
            shouldReconnect = false
            pausedByUser = false
            generation += 1
            teardownLocked()
            state = .stopped
        }
    }

    /// Временная пауза одного назначения без остановки эфира (F-08).
    func pause() {
        queue.async { [weak self] in
            guard let self else { return }
            pausedByUser = true
            shouldReconnect = false
            generation += 1
            teardownLocked()
            state = .paused
            AppLogger.shared.log("[\(label)] поставлено на паузу", category: "rtmp")
        }
    }

    func resume() {
        queue.async { [weak self] in
            guard let self else { return }
            pausedByUser = false
            shouldReconnect = true
            reconnectAttempt = 0
            startConnectionLocked()
        }
    }

    /// Отправить FLV-тег (typeId 9 — видео, 8 — аудио). До publishing теги дропаются,
    /// кроме того, сессия досылает конфигурационные теги по onPublishReady.
    func sendTag(typeId: UInt8, payload: Data, timestampMs: Int) {
        queue.async { [weak self] in
            guard let self, phase == .publishing, connection != nil else { return }
            let csid: UInt32 = typeId == 9 ? 6 : 7
            let timestamp = UInt32(max(0, min(timestampMs, Int(Int32.max))))
            sendMessageLocked(typeId: typeId, payload: payload, csid: csid,
                              streamId: streamID, timestampMs: timestamp)
        }
    }

    /// Байты, отправленные с прошлого вызова (для StreamMonitor).
    func drainBytesSent() -> Int {
        statsLock.lock()
        defer { statsLock.unlock() }
        let value = bytesSentWindow
        bytesSentWindow = 0
        return value
    }

    // MARK: Соединение

    private var useTLS: Bool { publishURL.scheme?.lowercased() == "rtmps" }

    private func startConnectionLocked() {
        guard let host = publishURL.host, !host.isEmpty else {
            state = .failed(message: "Некорректный URL назначения")
            return
        }
        let portValue = publishURL.port ?? (useTLS ? 443 : 1935)
        guard (1...65535).contains(portValue), let nwPort = NWEndpoint.Port(rawValue: UInt16(portValue)) else {
            state = .failed(message: "Некорректный порт в URL")
            return
        }

        // Явные TCP-опции в обоих режимах: голый NWParameters() на текущих iOS
        // отклоняется на этапе создания flow (NWError 22, EINVAL, вечный .waiting),
        // соединение не доходит даже до DNS/TCP. allowLocalEndpointReuse без
        // локального endpoint не нужен и туда же.
        let tcpOptions = NWProtocolTCP.Options()
        let parameters: NWParameters = useTLS
            ? NWParameters(tls: NWProtocolTLS.Options(), tcp: tcpOptions)
            : NWParameters(tls: nil, tcp: tcpOptions)

        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let connection = NWConnection(to: endpoint, using: parameters)
        self.connection = connection
        phase = .tcpConnecting
        state = .connecting
        receiveBuffer.removeAll()
        inboundStreams.removeAll()
        currentChunk = nil
        inboundChunkSize = 128
        loggedFirstServerChunk = false
        streamID = 0

        connection.stateUpdateHandler = { [weak self] newState in
            guard let self else { return }
            switch newState {
            case .ready:
                // Watchdog подключения НЕ отменяем: он страхует фазы handshake/connect/
                // createStream (срабатывает сам, если фаза к этому моменту ещё «до эфира»).
                if self.phase == .tcpConnecting {
                    self.sendHandshakeLocked()
                }
            case .failed(let error):
                self.scheduleReconnectLocked(reason: "Ошибка сети: \(error.localizedDescription)")
            case .waiting(let error):
                AppLogger.shared.log("[\(label)] ожидание сети: \(error.localizedDescription)", category: "rtmp")
            case .cancelled:
                if self.phase != .idle, self.shouldReconnect, !self.pausedByUser {
                    self.scheduleReconnectLocked(reason: "Соединение закрыто сервером")
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
        AppLogger.shared.log("[\(label)] подключение к \(AppLogger.redacted(urlString: publishURL.absoluteString))", category: "rtmp")
        scheduleConnectWatchdogLocked()
    }

    private func teardownLocked() {
        connectWatchdog?.cancel()
        publishWatchdog?.cancel()
        phase = .idle
        connection?.cancel()
        connection = nil
        receiveBuffer.removeAll()
        inboundStreams.removeAll()
        currentChunk = nil
        streamID = 0
    }

    private func scheduleReconnectLocked(reason: String) {
        teardownLocked()
        guard shouldReconnect, !pausedByUser else {
            if state != .paused { state = .failed(message: reason) }
            return
        }
        reconnectAttempt += 1
        guard backoff.shouldRetry(attempt: reconnectAttempt) else {
            shouldReconnect = false
            state = .failed(message: "\(reason). Исчерпаны попытки переподключения.")
            AppLogger.shared.log("[\(label)] \(reason); попытки исчерпаны", category: "rtmp")
            return
        }
        let delay = backoff.delay(forAttempt: reconnectAttempt)
        state = .reconnecting(attempt: reconnectAttempt)
        AppLogger.shared.log("[\(label)] \(reason); переподключение №\(reconnectAttempt) через \(String(format: "%.1f", delay)) с", category: "rtmp")
        let gen = generation
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.shouldReconnect, !self.pausedByUser, self.generation == gen else { return }
            self.startConnectionLocked()
        }
    }

    private func scheduleConnectWatchdogLocked() {
        connectWatchdog?.cancel()
        let item = DispatchWorkItem { [weak self] in
            // Покрываем все фазы до отправки publish: если сервер молчит после
            // handshake (нет _result на connect/createStream), без этого клиент
            // висел в «Подключение…» вечно. publishSent ведёт свой watchdog.
            guard let self, self.phase == .tcpConnecting || self.phase == .handshakeReceive
                || self.phase == .connectSent || self.phase == .createStreamSent else { return }
            self.scheduleReconnectLocked(reason: "Тайм-аут подключения (10 с)")
        }
        connectWatchdog = item
        queue.asyncAfter(deadline: .now() + 10, execute: item)
    }

    // MARK: Handshake (C0/C1/S0/S1/S2/C2)

    private func sendHandshakeLocked() {
        var packet = Data()
        packet.append(0x03) // C0: версия протокола
        packet.reserveCapacity(1536)
        // ffmpeg шлёт C1.time = 0 — повторяем для совместимости со строгими серверами.
        packet.append(contentsOf: [0, 0, 0, 0])           // C1.time
        packet.append(contentsOf: [0, 0, 0, 0])           // C1.zero
        packet.append(contentsOf: randomBytes(1528))      // C1.random
        phase = .handshakeReceive
        sendRawLocked(packet) { [weak self] error in
            if let error {
                self?.scheduleReconnectLocked(reason: "Ошибка handshake: \(error.localizedDescription)")
            }
        }
        startReceiveLoopLocked()
    }

    private func handleHandshakeCompleteLocked(s1: Data) {
        // C2 — точное эхо S1 целиком (ffmpeg/librtmp так и делают): строгие серверы
        // сверяют и random-часть; свой random вместо неё они отбраковывают закрытием.
        sendRawLocked(s1, completion: nil)

        phase = .connectSent
        AppLogger.shared.log("[\(label)] handshake завершён, отправляю connect", category: "rtmp")
        // librtmp/ffmpeg шлют Window Acknowledgement Size ДО connect — ряд ingest
        // (в т.ч. Twitch) без него сразу закрывает соединение после handshake.
        // Set Chunk Size остаётся после _result (как в 063836a+).
        sendWindowAckSizeLocked(UInt32(2_500_000))
        sendSetChunkSizeLocked(UInt32(outboundChunkSize))
        sendConnectCommandLocked()
    }

    private func randomBytes(_ count: Int) -> [UInt8] {
        (0..<count).map { _ in UInt8.random(in: UInt8.min...UInt8.max) }
    }

    // MARK: Команды подключения

    private func publishURLComponents() {
        let components = publishURL.pathComponents.filter { $0 != "/" }
        if components.count >= 2 {
            streamKey = components.last ?? ""
            appName = components.dropLast().joined(separator: "/")
        } else if components.count == 1 {
            appName = components[0]
            streamKey = ""
        } else {
            appName = ""
            streamKey = ""
        }
    }

    private func tcURL() -> String {
        var base = "\(publishURL.scheme ?? "rtmp")://\(publishURL.host ?? "")"
        if let port = publishURL.port {
            base += ":\(port)"
        }
        if !appName.isEmpty { base += "/" + appName }
        return base
    }

    private func sendConnectCommandLocked() {
        let options: [(String, AMF0Value)] = [
            ("app", .string(appName)),
            ("flashVer", .string("FMLE/3.0 (compatible; Lavf63.16.100)")),
            ("swfUrl", .string(tcURL())),
            ("tcUrl", .string(tcURL())),
            ("fpad", .boolean(false)),
            ("capabilities", .number(239)),
            ("audioCodecs", .number(4078)),
            ("videoCodecs", .number(252)),
            ("videoFunction", .number(1)),
            ("objectEncoding", .number(0)),
        ]
        let payload = AMF0Value.encodeCommand(name: "connect", transaction: 0, args: [.object(options)])
        let hex = payload.map { String(format: "%02x", $0) }.joined()
        AppLogger.shared.log("[\(label)] connect payload (\(payload.count) B): \(hex)", category: "rtmp")
        // Invoke-команды ffmpeg/librtmp шлют на chunk stream 8; Twitch на csid 3
        // соединение после connect просто закрывает.
        sendMessageLocked(typeId: 20, payload: payload, csid: 8, streamId: 0, timestampMs: 0)
    }

    private func sendCreateStreamCommandLocked() {
        let payload = AMF0Value.encodeCommand(name: "createStream", transaction: 0, args: [.null])
        sendMessageLocked(typeId: 20, payload: payload, csid: 8, streamId: 0, timestampMs: 0)
    }

    private func sendPublishCommandLocked() {
        let payload = AMF0Value.encodeCommand(name: "publish", transaction: 0,
                                              args: [.null, .string(streamKey), .string("live")])
        sendMessageLocked(typeId: 20, payload: payload, csid: 8, streamId: streamID, timestampMs: 0)
        // Некоторые серверы не шлют NetStream.Publish.Start — watchdog всё равно переводит в эфир.
        publishWatchdog?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.phase == .publishSent else { return }
            AppLogger.shared.log("[\(label)] нет NetStream.Publish.Start за 8 с — считаем стрим опубликованным", category: "rtmp")
            self.finishPublishingLocked()
        }
        publishWatchdog = item
        queue.asyncAfter(deadline: .now() + 8, execute: item)
    }

    private func finishPublishingLocked() {
        publishWatchdog?.cancel()
        phase = .publishing
        reconnectAttempt = 0
        state = .publishing
        AppLogger.shared.log("[\(label)] в эфире", category: "rtmp")
        onPublishReady?(self)
    }

    // MARK: Сообщения

    private func sendSetChunkSizeLocked(_ size: UInt32) {
        sendMessageLocked(typeId: 1, payload: Data(size.bigEndianAMFBytes), csid: 2, streamId: 0, timestampMs: 0)
    }

    private func sendWindowAckSizeLocked(_ size: UInt32) {
        sendMessageLocked(typeId: 5, payload: Data(size.bigEndianAMFBytes), csid: 2, streamId: 0, timestampMs: 0)
    }

    private func sendUserControlStreamBeginLocked(_ id: UInt32) {
        var payload = Data()
        payload.append(contentsOf: UInt16(0).bigEndianAMFBytes) // событие 0 = StreamBegin
        payload.append(contentsOf: id.bigEndianAMFBytes)
        sendMessageLocked(typeId: 4, payload: payload, csid: 2, streamId: 0, timestampMs: 0)
    }

    /// Отправка одного сообщения: fmt0 на первом чанке, fmt3 — на последующих.
    private func sendMessageLocked(typeId: UInt8, payload: Data, csid: UInt32, streamId: UInt32, timestampMs: UInt32) {
        guard let connection else { return }
        var out = Data()
        out.reserveCapacity(payload.count + 16)

        let useExtended = timestampMs >= 0xFF_FFFF
        let tsField = useExtended ? UInt32(0xFF_FFFF) : timestampMs
        out.append(UInt8(csid & 0x3F)) // fmt0, csid < 64 для всех наших потоков
        out.append(contentsOf: [UInt8((tsField >> 16) & 0xFF), UInt8((tsField >> 8) & 0xFF), UInt8(tsField & 0xFF)])
        let length = payload.count
        out.append(contentsOf: [UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)])
        out.append(typeId)
        // Stream ID в заголовке — little-endian.
        out.append(contentsOf: [UInt8(streamId & 0xFF), UInt8((streamId >> 8) & 0xFF),
                                UInt8((streamId >> 16) & 0xFF), UInt8((streamId >> 24) & 0xFF)])
        if useExtended {
            out.append(contentsOf: timestampMs.bigEndianAMFBytes)
        }

        var offset = 0
        var isFirstChunk = true
        repeat {
            if !isFirstChunk {
                out.append(0xC0 | UInt8(csid & 0x3F)) // fmt3
                if useExtended {
                    out.append(contentsOf: timestampMs.bigEndianAMFBytes)
                }
            }
            let take = min(outboundChunkSize, payload.count - offset)
            if take > 0 {
                out.append(payload.subdata(in: offset..<(offset + take)))
                offset += take
            }
            isFirstChunk = false
        } while offset < payload.count

        if typeId == 20 {
            let hex = out.prefix(16).map { String(format: "%02x", $0) }.joined()
            AppLogger.shared.log("[\(label)] chunk header: \(hex) (всего \(out.count) B)", category: "rtmp")
        }
        statsLock.lock()
        bytesSentWindow += out.count
        statsLock.unlock()
        connection.send(content: out, completion: .contentProcessed { _ in })
    }

    private func sendRawLocked(_ data: Data, completion: ((Error?) -> Void)?) {
        guard let connection else { completion?(NSError(domain: "RTMPClient", code: -1)); return }
        connection.send(content: data, completion: .contentProcessed { error in
            completion?(error)
        })
    }

    // MARK: Приём и парсинг входящих чанков

    private func startReceiveLoopLocked() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                self.scheduleReconnectLocked(reason: "Ошибка приёма: \(error.localizedDescription)")
                return
            }
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                self.processReceiveBufferLocked()
            }
            if isComplete {
                // EOF от сервера посреди рукопожатия/публикации: раньше приём просто
                // останавливался, и клиент висел в «Подключение…» без единой строки в логе.
                if self.phase != .idle {
                    self.scheduleReconnectLocked(reason: "Сервер закрыл соединение")
                }
                return
            }
            if self.connection != nil, self.phase != .idle {
                self.startReceiveLoopLocked()
            }
        }
    }

    private func processReceiveBufferLocked() {
        if phase == .handshakeReceive {
            guard receiveBuffer.count >= 3073 else { return } // S0 + S1 + S2
            let s1 = receiveBuffer.subdata(in: 1..<1537)
            receiveBuffer.removeFirst(3073)
            handleHandshakeCompleteLocked(s1: s1)
        }
        parseMessagesLocked()
    }

    private struct InboundStreamState {
        var timestamp: UInt32 = 0
        var delta: UInt32 = 0
        var messageLength: Int = 0
        var messageType: UInt8 = 0
        var streamID: UInt32 = 0
        var usesExtendedTimestamp = false
        var partialData = Data()
    }

    private func parseMessagesLocked() {
        if phase == .connectSent && !loggedFirstServerChunk && !receiveBuffer.isEmpty {
            loggedFirstServerChunk = true
            let hex = receiveBuffer.prefix(48).map { String(format: "%02x", $0) }.joined()
            AppLogger.shared.log("[\(label)] первые байты сервера: \(hex)", category: "rtmp")
        }
        while !receiveBuffer.isEmpty {
            // Продолжаем текущий чанк?
            if let current = currentChunk {
                let take = min(current.remaining, receiveBuffer.count)
                guard take > 0 else { break }
                let slice = receiveBuffer.prefix(take)
                receiveBuffer.removeFirst(take)
                currentChunk?.remaining -= take
                if currentChunk?.remaining == 0 { currentChunk = nil }
                guard var stream = inboundStreams[current.csid] else { continue }
                stream.partialData.append(slice)
                inboundStreams[current.csid] = stream
                if stream.partialData.count >= stream.messageLength {
                    let payload = stream.partialData
                    let type = stream.messageType
                    stream.partialData = Data()
                    inboundStreams[current.csid] = stream
                    dispatchMessageLocked(typeId: type, payload: payload)
                    if phase == .idle { return } // teardown во время dispatch
                }
                continue
            }

            // Новый заголовок чанка.
            guard let header = parseChunkHeaderLocked() else { break }
            receiveBuffer.removeFirst(header.totalLength)

            var stream = inboundStreams[header.csid] ?? InboundStreamState()
            switch header.fmt {
            case 0:
                stream.timestamp = header.extendedTimestamp ?? header.field24
                stream.messageLength = header.messageLength ?? 0
                stream.messageType = header.messageType ?? 0
                stream.streamID = header.streamID ?? 0
                stream.usesExtendedTimestamp = header.isExtended
            case 1:
                stream.delta = header.extendedTimestamp ?? header.field24
                stream.timestamp &+= stream.delta
                stream.messageLength = header.messageLength ?? 0
                stream.messageType = header.messageType ?? 0
                stream.usesExtendedTimestamp = header.isExtended
            case 2:
                stream.delta = header.extendedTimestamp ?? header.field24
                stream.timestamp &+= stream.delta
                stream.usesExtendedTimestamp = header.isExtended
            default:
                break // fmt3: всё как в прошлый раз
            }
            inboundStreams[header.csid] = stream

            let remaining = stream.messageLength - stream.partialData.count
            if remaining <= 0 {
                let payload = stream.partialData
                let type = stream.messageType
                stream.partialData = Data()
                inboundStreams[header.csid] = stream
                dispatchMessageLocked(typeId: type, payload: payload)
                if phase == .idle { return }
            } else {
                currentChunk = (csid: header.csid, remaining: min(inboundChunkSize, remaining))
            }
        }
    }

    private struct ParsedHeader {
        var fmt: Int
        var csid: UInt32
        var field24: UInt32 // timestamp (fmt0) или delta (fmt1/2)
        var isExtended: Bool
        var extendedTimestamp: UInt32?
        var messageLength: Int?
        var messageType: UInt8?
        var streamID: UInt32?
        var totalLength: Int
    }

    /// Парсит заголовок из начала receiveBuffer; nil — данных пока не хватает.
    private func parseChunkHeaderLocked() -> ParsedHeader? {
        let bytes = [UInt8](receiveBuffer.prefix(18))
        guard let first = bytes.first else { return nil }
        let fmt = Int(first >> 6)
        var csid = UInt32(first & 0x3F)
        var index = 1
        if csid == 0 {
            guard bytes.count > index else { return nil }
            csid = UInt32(bytes[index]) + 64
            index += 1
        } else if csid == 1 {
            guard bytes.count > index + 1 else { return nil }
            csid = (UInt32(bytes[index]) << 8 | UInt32(bytes[index + 1])) + 64
            index += 2
        }

        let fieldLength = [11, 7, 3, 0][fmt]
        var needed = index + fieldLength
        // Для fmt3 расширенный timestamp присутствует, если был у предыдущего сообщения потока.
        if fmt == 3, let previous = inboundStreams[csid], previous.usesExtendedTimestamp {
            needed += 4
        }
        guard bytes.count >= needed else { return nil }

        func u24(at offset: Int) -> UInt32 {
            UInt32(bytes[offset]) << 16 | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2])
        }

        var header = ParsedHeader(fmt: fmt, csid: csid, field24: 0, isExtended: false,
                                  extendedTimestamp: nil, messageLength: nil, messageType: nil,
                                  streamID: nil, totalLength: index + fieldLength)
        switch fmt {
        case 0:
            header.field24 = u24(at: index)
            header.messageLength = Int(u24(at: index + 3))
            header.messageType = bytes[index + 6]
            let s = index + 7
            header.streamID = UInt32(bytes[s]) | UInt32(bytes[s + 1]) << 8 | UInt32(bytes[s + 2]) << 16 | UInt32(bytes[s + 3]) << 24
        case 1:
            header.field24 = u24(at: index)
            header.messageLength = Int(u24(at: index + 3))
            header.messageType = bytes[index + 6]
        case 2:
            header.field24 = u24(at: index)
        default:
            break
        }

        header.isExtended = fmt < 3 && header.field24 == 0xFF_FFFF
        if header.isExtended {
            // Расширенный timestamp мог ещё не прийти (разбивка по TCP-пакетам) — ждём.
            guard bytes.count >= index + fieldLength + 4 else { return nil }
            let extOffset = index + fieldLength
            header.extendedTimestamp = UInt32(bytes[extOffset]) << 24
                | UInt32(bytes[extOffset + 1]) << 16
                | UInt32(bytes[extOffset + 2]) << 8
                | UInt32(bytes[extOffset + 3])
            header.totalLength += 4
        } else if fmt == 3, let previous = inboundStreams[csid], previous.usesExtendedTimestamp {
            header.totalLength += 4 // само значение не нужно
        }
        return header
    }

    private func dispatchMessageLocked(typeId: UInt8, payload: Data) {
        switch typeId {
        case 1: // Set Chunk Size
            if payload.count >= 4 {
                inboundChunkSize = min(16 * 1024 * 1024, max(1, Int(payload.uint32BigEndian)))
            }
        case 4: // User Control
            break
        case 20: // Command (AMF0)
            let values = AMF0Decoder.decodeAll(payload)
            if let name = values.first?.stringValue {
                AppLogger.shared.log("[\(label)] команда сервера: \(name)", category: "rtmp")
            }
            handleCommandLocked(values)
        default:
            break // ACK / peer bandwidth / прочее не требует действий
        }
    }

    private func handleCommandLocked(_ values: [AMF0Value]) {
        guard let name = values.first?.stringValue else { return }

        switch phase {
        case .connectSent:
            if name == "_result" {
                sendUserControlStreamBeginLocked(1)
                sendSetChunkSizeLocked(UInt32(outboundChunkSize))
                sendWindowAckSizeLocked(UInt32(2_500_000))
                sendCreateStreamCommandLocked()
                phase = .createStreamSent
            } else if name == "_error" {
                scheduleReconnectLocked(reason: "Сервер отклонил connect")
            }
        case .createStreamSent:
            if name == "_result" {
                if values.count > 3, let id = values[3].numberValue,
                   id > 0, id <= Double(UInt32.max) {
                    streamID = UInt32(id)
                }
                sendPublishCommandLocked()
                phase = .publishSent
            } else if name == "_error" {
                scheduleReconnectLocked(reason: "Сервер отклонил createStream")
            }
        case .publishSent:
            if name == "onStatus", let info = values.last, let code = info.value(forKey: "code")?.stringValue {
                if code.contains("Publish.Start") || code.contains("NetStream.Publish.Start") {
                    finishPublishingLocked()
                } else if code.contains("Publish.BadName") || code.contains("Failed") {
                    scheduleReconnectLocked(reason: "Сервер отклонил publish (\(code))")
                }
            }
        default:
            break
        }
    }
}

// MARK: - Локальный RTMP-релей (принимает publish с DJI-камеры по локальной сети)

/// Мини-сервер RTMP (publish-only): DJI-камера публикует FLV-теги на телефон
/// (точка доступа, IP 172.20.10.1), а StreamSession пересылает их обычным
/// RTMPClient'ом на настоящее назначение (Twitch и т.д.).
/// Камера при этом не ходит в интернет и не резолвит DNS — только LAN-достучаемость
/// до телефона, что и нужно для работы вне дома без роутера.
final class RTMPRelayServer {
    /// Полный медиа-тег от камеры: (typeId 8/9, timestamp мс, payload).
    var onTag: ((UInt8, UInt32, Data) -> Void)?
    /// Камера начала публикацию на релей.
    var onPublish: (() -> Void)?
    var onError: ((String) -> Void)?

    static let port: UInt16 = 1935
    /// Адрес публикации для камеры: IP точки доступа iPhone фиксирован iOS (172.20.10.1).
    /// Путь/«ключ» произвольны и игнорируются — настоящее назначение задано в приложении.
    static var publishURL: URL { URL(string: "rtmp://172.20.10.1/app/relay")! }

    private let queue = DispatchQueue(label: "rtmp.relay.server", qos: .userInitiated)
    private var listener: NWListener?
    private var connection: NWConnection?
    private var buffer = Data()
    private var handshakeDone = false
    private var published = false

    private var inboundChunkSize = 128
    private let outboundChunkSize = 8192

    private struct InboundStreamState {
        var timestamp: UInt32 = 0
        var delta: UInt32 = 0
        var messageLength: Int = 0
        var messageType: UInt8 = 0
        var streamID: UInt32 = 0
        var usesExtendedTimestamp = false
        var partialData = Data()
    }

    private var inboundStreams: [UInt32: InboundStreamState] = [:]
    private var currentChunk: (csid: UInt32, remaining: Int)?

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.listener == nil else { return }
            let tcpOptions = NWProtocolTCP.Options()
            let params: NWParameters = NWParameters(tls: nil, tcp: tcpOptions)
            guard let port = NWEndpoint.Port(rawValue: Self.port) else {
                AppLogger.shared.log("Релей RTMP: некорректный порт \(Self.port)", category: "rtmp")
                self.onError?("Не удалось поднять локальный RTMP-релей")
                return
            }
            let createdListener: NWListener
            do {
                createdListener = try NWListener(port: port, using: params)
            } catch {
                AppLogger.shared.log("Релей RTMP: не удалось создать listener на порту \(Self.port)", category: "rtmp")
                self.onError?("Не удалось поднять локальный RTMP-релей")
                return
            }
            self.listener = createdListener
            createdListener.stateUpdateHandler = { [weak self] state in
                self?.handleListenerState(state)
            }
            createdListener.newConnectionHandler = { [weak self] conn in
                self?.acceptLocked(conn)
            }
            createdListener.start(queue: self.queue)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.connection?.cancel()
            self.connection = nil
            self.listener?.cancel()
            self.listener = nil
            self.resetParserLocked()
        }
    }

    // MARK: Соединение камеры

    private func acceptLocked(_ conn: NWConnection) {
        guard connection == nil else {
            AppLogger.shared.log("Релей RTMP: второе подключение отклонено", category: "rtmp")
            conn.cancel()
            return
        }
        connection = conn
        resetParserLocked()
        conn.stateUpdateHandler = { [weak self] state in
            self?.handleConnectionState(state)
        }
        conn.start(queue: queue)
    }

    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            AppLogger.shared.log("Релей RTMP готов (порт \(Self.port)), ждём камеру…", category: "rtmp")
        case .failed(let error):
            let message: String = error.localizedDescription
            AppLogger.shared.log("Релей RTMP: listener ошибка \(message)", category: "rtmp")
            onError?("Локальный релей RTMP недоступен: \(message)")
        default:
            break
        }
    }

    private func handleConnectionState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            AppLogger.shared.log("Релей RTMP: камера подключилась", category: "rtmp")
            receiveLocked()
        case .failed(let error):
            let message: String = error.localizedDescription
            AppLogger.shared.log("Релей RTMP: соединение закрыто (\(message))", category: "rtmp")
            teardownConnectionLocked()
        case .cancelled:
            teardownConnectionLocked()
        default:
            break
        }
    }

    private func teardownConnectionLocked() {
        connection = nil
        published = false
        resetParserLocked()
    }

    private func resetParserLocked() {
        buffer = Data()
        handshakeDone = false
        inboundChunkSize = 128
        inboundStreams = [:]
        currentChunk = nil
    }

    private func receiveLocked() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                AppLogger.shared.log("Релей RTMP: ошибка приёма \(error.localizedDescription)", category: "rtmp")
                self.teardownConnectionLocked()
                return
            }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.processBufferLocked()
            }
            if isComplete {
                self.teardownConnectionLocked()
                return
            }
            if self.connection != nil {
                self.receiveLocked()
            }
        }
    }

    private func processBufferLocked() {
        if !handshakeDone {
            guard buffer.count >= 1537 else { return } // C0 + C1
            let c1 = buffer.subdata(in: 1..<1537)
            buffer.removeFirst(1537)
            handshakeDone = true
            // S0 + S1 (время 0, резерв 0, случайные байты) + S2 (эхо C1 целиком).
            var reply = Data([0x03])
            reply.append(contentsOf: [UInt8](repeating: 0, count: 8))
            for _ in 0..<1528 {
                let randomByte = UInt8.random(in: 0...255)
                reply.append(randomByte)
            }
            reply.append(c1)
            sendRawLocked(reply)
            AppLogger.shared.log("Релей RTMP: handshake завершён", category: "rtmp")
        }
        parseMessagesLocked()
    }

    // MARK: Приём и парсинг чанков (та же логика, что у RTMPClient)

    private func parseMessagesLocked() {
        while !buffer.isEmpty {
            // Продолжаем текущий чанк?
            if let current = currentChunk {
                let take = min(current.remaining, buffer.count)
                guard take > 0 else { break }
                let slice = buffer.prefix(take)
                buffer.removeFirst(take)
                currentChunk?.remaining -= take
                if currentChunk?.remaining == 0 { currentChunk = nil }
                guard var stream = inboundStreams[current.csid] else { continue }
                stream.partialData.append(slice)
                inboundStreams[current.csid] = stream
                if stream.partialData.count >= stream.messageLength {
                    let payload = stream.partialData
                    let type = stream.messageType
                    let timestamp = stream.timestamp
                    stream.partialData = Data()
                    inboundStreams[current.csid] = stream
                    dispatchMessageLocked(typeId: type, timestamp: timestamp, payload: payload)
                }
                continue
            }

            // Новый заголовок чанка.
            guard let header = parseChunkHeaderLocked() else { break }
            buffer.removeFirst(header.totalLength)

            var stream = inboundStreams[header.csid] ?? InboundStreamState()
            switch header.fmt {
            case 0:
                stream.timestamp = header.extendedTimestamp ?? header.field24
                stream.messageLength = header.messageLength ?? 0
                stream.messageType = header.messageType ?? 0
                stream.streamID = header.streamID ?? 0
                stream.usesExtendedTimestamp = header.isExtended
            case 1:
                stream.delta = header.extendedTimestamp ?? header.field24
                stream.timestamp &+= stream.delta
                stream.messageLength = header.messageLength ?? 0
                stream.messageType = header.messageType ?? 0
                stream.usesExtendedTimestamp = header.isExtended
            case 2:
                stream.delta = header.extendedTimestamp ?? header.field24
                stream.timestamp &+= stream.delta
                stream.usesExtendedTimestamp = header.isExtended
            default:
                break // fmt3: всё как в прошлый раз
            }
            inboundStreams[header.csid] = stream

            let remaining = stream.messageLength - stream.partialData.count
            if remaining <= 0 {
                let payload = stream.partialData
                let type = stream.messageType
                let timestamp = stream.timestamp
                stream.partialData = Data()
                inboundStreams[header.csid] = stream
                dispatchMessageLocked(typeId: type, timestamp: timestamp, payload: payload)
            } else {
                currentChunk = (csid: header.csid, remaining: min(inboundChunkSize, remaining))
            }
        }
    }

    private struct ParsedHeader {
        var fmt: Int
        var csid: UInt32
        var field24: UInt32
        var isExtended: Bool
        var extendedTimestamp: UInt32?
        var messageLength: Int?
        var messageType: UInt8?
        var streamID: UInt32?
        var totalLength: Int
    }

    /// Парсит заголовок из начала буфера; nil — данных пока не хватает.
    private func parseChunkHeaderLocked() -> ParsedHeader? {
        let bytes = [UInt8](buffer.prefix(18))
        guard let first = bytes.first else { return nil }
        let fmt = Int(first >> 6)
        var csid = UInt32(first & 0x3F)
        var index = 1
        if csid == 0 {
            guard bytes.count > index else { return nil }
            csid = UInt32(bytes[index]) + 64
            index += 1
        } else if csid == 1 {
            guard bytes.count > index + 1 else { return nil }
            csid = (UInt32(bytes[index]) << 8 | UInt32(bytes[index + 1])) + 64
            index += 2
        }

        let fieldLength = [11, 7, 3, 0][fmt]
        var needed = index + fieldLength
        if fmt == 3, let previous = inboundStreams[csid], previous.usesExtendedTimestamp {
            needed += 4
        }
        guard bytes.count >= needed else { return nil }

        func u24(at offset: Int) -> UInt32 {
            UInt32(bytes[offset]) << 16 | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2])
        }

        var header = ParsedHeader(fmt: fmt, csid: csid, field24: 0, isExtended: false,
                                  extendedTimestamp: nil, messageLength: nil, messageType: nil,
                                  streamID: nil, totalLength: index + fieldLength)
        switch fmt {
        case 0:
            header.field24 = u24(at: index)
            header.messageLength = Int(u24(at: index + 3))
            header.messageType = bytes[index + 6]
            let s = index + 7
            header.streamID = UInt32(bytes[s]) | UInt32(bytes[s + 1]) << 8 | UInt32(bytes[s + 2]) << 16 | UInt32(bytes[s + 3]) << 24
        case 1:
            header.field24 = u24(at: index)
            header.messageLength = Int(u24(at: index + 3))
            header.messageType = bytes[index + 6]
        case 2:
            header.field24 = u24(at: index)
        default:
            break
        }

        header.isExtended = fmt < 3 && header.field24 == 0xFF_FFFF
        if header.isExtended {
            guard bytes.count >= index + fieldLength + 4 else { return nil }
            let extOffset = index + fieldLength
            header.extendedTimestamp = UInt32(bytes[extOffset]) << 24
                | UInt32(bytes[extOffset + 1]) << 16
                | UInt32(bytes[extOffset + 2]) << 8
                | UInt32(bytes[extOffset + 3])
            header.totalLength += 4
        } else if fmt == 3, let previous = inboundStreams[csid], previous.usesExtendedTimestamp {
            header.totalLength += 4
        }
        return header
    }

    private func dispatchMessageLocked(typeId: UInt8, timestamp: UInt32, payload: Data) {
        switch typeId {
        case 1: // Set Chunk Size от камеры
            if payload.count >= 4 {
                inboundChunkSize = min(16 * 1024 * 1024, max(1, Int(payload.uint32BigEndian)))
            }
        case 20: // Команды AMF0
            handleCommandLocked(AMF0Decoder.decodeAll(payload))
        case 8, 9: // Аудио/видео теги — наверх в сессию
            onTag?(typeId, timestamp, payload)
        default:
            break // ACK / user control / прочее игнорируем
        }
    }

    private func handleCommandLocked(_ values: [AMF0Value]) {
        guard let name = values.first?.stringValue else { return }
        var transaction = 0.0
        if values.count > 1, let value = values[1].numberValue {
            transaction = value
        }
        switch name {
        case "connect":
            // Сначала размер чанка и окно подтверждений, затем _result.
            let chunkSizePayload: Data = Data(UInt32(32768).bigEndianAMFBytes)
            let windowAckPayload: Data = Data(UInt32(2_500_000).bigEndianAMFBytes)
            sendMessageLocked(typeId: 1, payload: chunkSizePayload, csid: 2, streamId: 0, timestampMs: 0)
            sendMessageLocked(typeId: 5, payload: windowAckPayload, csid: 2, streamId: 0, timestampMs: 0)
            let info: [(String, AMF0Value)] = [
                ("level", .string("status")),
                ("code", .string("NetConnection.Connect.Success")),
                ("description", .string("Connection succeeded.")),
                ("capabilities", .number(239)),
                ("objectEncoding", .number(0)),
            ]
            let connectArgs: [AMF0Value] = [.null, .object(info)]
            let payload = AMF0Value.encodeCommand(name: "_result", transaction: transaction, args: connectArgs)
            sendMessageLocked(typeId: 20, payload: payload, csid: 8, streamId: 0, timestampMs: 0)
        case "createStream":
            let createArgs: [AMF0Value] = [.null, .number(1)]
            let payload = AMF0Value.encodeCommand(name: "_result", transaction: transaction, args: createArgs)
            sendMessageLocked(typeId: 20, payload: payload, csid: 8, streamId: 0, timestampMs: 0)
        case "publish", "FCpublish":
            let info: [(String, AMF0Value)] = [
                ("level", .string("status")),
                ("code", .string("NetStream.Publish.Start")),
                ("description", .string("Publishing.")),
            ]
            let publishArgs: [AMF0Value] = [.null, .object(info)]
            let payload = AMF0Value.encodeCommand(name: "onStatus", transaction: 0, args: publishArgs)
            sendMessageLocked(typeId: 20, payload: payload, csid: 8, streamId: 1, timestampMs: 0)
            if !published {
                published = true
                AppLogger.shared.log("Релей RTMP: камера опубликовала поток", category: "rtmp")
                onPublish?()
            }
        case "deleteStream", "FCUnpublish":
            published = false
        default:
            break
        }
    }

    // MARK: Отправка камере

    private func sendRawLocked(_ data: Data) {
        guard let connection else { return }
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    /// Отправка одного сообщения: fmt0 на первом чанке, fmt3 — на последующих.
    private func sendMessageLocked(typeId: UInt8, payload: Data, csid: UInt32, streamId: UInt32, timestampMs: UInt32) {
        guard let connection else { return }
        var out = Data()
        out.reserveCapacity(payload.count + 16)

        let useExtended = timestampMs >= 0xFF_FFFF
        let tsField = useExtended ? UInt32(0xFF_FFFF) : timestampMs
        out.append(UInt8(csid & 0x3F))
        out.append(contentsOf: [UInt8((tsField >> 16) & 0xFF), UInt8((tsField >> 8) & 0xFF), UInt8(tsField & 0xFF)])
        let length = payload.count
        out.append(contentsOf: [UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)])
        out.append(typeId)
        out.append(contentsOf: [UInt8(streamId & 0xFF), UInt8((streamId >> 8) & 0xFF),
                                UInt8((streamId >> 16) & 0xFF), UInt8((streamId >> 24) & 0xFF)])
        if useExtended {
            out.append(contentsOf: timestampMs.bigEndianAMFBytes)
        }

        var offset = 0
        var isFirstChunk = true
        repeat {
            if !isFirstChunk {
                out.append(0xC0 | UInt8(csid & 0x3F))
                if useExtended {
                    out.append(contentsOf: timestampMs.bigEndianAMFBytes)
                }
            }
            let take = min(outboundChunkSize, payload.count - offset)
            if take > 0 {
                out.append(payload.subdata(in: offset..<(offset + take)))
                offset += take
            }
            isFirstChunk = false
        } while offset < payload.count

        connection.send(content: out, completion: .contentProcessed { _ in })
    }
}
