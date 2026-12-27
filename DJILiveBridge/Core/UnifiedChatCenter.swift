import Combine
import Foundation

/// Единый чат всех площадок: агрегирует провайдеров (Twitch/YouTube/VK/custom/демо)
/// в одну ленту, дедуплицирует, при включённой озвучке передаёт новые сообщения
/// в ChatSpeechAnnouncer (голосом, локально на iPhone).
@MainActor
final class UnifiedChatCenter: ObservableObject {
    @Published private(set) var messages: [ChatMessage] = []
    @Published private(set) var providerStates: [UUID: ChatProviderState] = [:]
    @Published private(set) var providerPlatforms: [UUID: ChatPlatform] = [:]
    /// Результат последней отправки «во все чаты» (для UI).
    @Published var lastSendReport: String?

    @Published var settings: ChatSettings {
        didSet {
            settings.save()
            announcer.configure(settings)
            if isRunning, oldValue.demoEnabled != settings.demoEnabled {
                if settings.demoEnabled {
                    if providers[Self.demoDestinationID] == nil {
                        register(DemoChatProvider(destinationID: Self.demoDestinationID))
                    }
                } else if let demo = providers[Self.demoDestinationID] {
                    demo.stop()
                    providers.removeValue(forKey: Self.demoDestinationID)
                    providerStates.removeValue(forKey: Self.demoDestinationID)
                    providerPlatforms.removeValue(forKey: Self.demoDestinationID)
                }
            }
        }
    }

    let announcer = ChatSpeechAnnouncer()

    private var providers: [UUID: any ChatProvider] = [:]
    private var cancellables = Set<AnyCancellable>()
    private var seenMessageIDs = Set<String>()
    private(set) var isRunning = false
    /// Идёт ли сейчас эфир (ставит StreamSession через HomeView/LiveView).
    var isStreaming = false {
        didSet {
            if !isStreaming, settings.onlyWhileLive {
                announcer.stopAll()
            }
        }
    }

    static let demoDestinationID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    private let maxMessages = 400

    init() {
        settings = ChatSettings.load()
        announcer.configure(settings)
        // Индикаторы «говорит / в очереди» аннонсера должны обновлять UI панели чата.
        announcer.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    // MARK: Жизненный цикл

    /// Запустить провайдеры по включённым назначениям со включённым чатом.
    func start(destinations: [StreamDestination]) {
        stopProviders()
        messages.removeAll()
        seenMessageIDs.removeAll()
        isRunning = true

        for destination in destinations where destination.isEnabled && destination.chatEnabled {
            guard let provider = makeProvider(for: destination) else { continue }
            register(provider)
        }
        if settings.demoEnabled {
            register(DemoChatProvider(destinationID: Self.demoDestinationID))
        }
        AppLogger.shared.log("Единый чат запущен: провайдеров \(providers.count)", category: "chat")
    }

    func stop() {
        isRunning = false
        stopProviders()
        announcer.stopAll()
    }

    private func stopProviders() {
        for provider in providers.values { provider.stop() }
        providers.removeAll()
        providerStates.removeAll()
        providerPlatforms.removeAll()
    }

    private func register(_ provider: any ChatProvider) {
        let id = provider.destinationID
        providers[id] = provider
        providerPlatforms[id] = provider.platform
        providerStates[id] = .idle
        provider.onMessage = { [weak self] message in
            self?.append(message)
        }
        provider.onStateChange = { [weak self] state in
            self?.providerStates[id] = state
        }
        provider.onRemoveMessage = { [weak self] providerMessageID in
            guard let self else { return }
            let target = "\(provider.platform.rawValue):\(providerMessageID)"
            messages.removeAll { $0.id == target }
        }
        provider.onRemoveAllFromAuthor = { [weak self] author in
            guard let self else { return }
            let lowered = author.lowercased()
            messages.removeAll {
                $0.platform == provider.platform && $0.author.lowercased() == lowered
            }
            AppLogger.shared.log("Чат: удалены сообщения автора \(author) (\(provider.platform.displayName))", category: "chat")
        }
        provider.start()
    }

    private func makeProvider(for destination: StreamDestination) -> (any ChatProvider)? {
        switch destination.platform {
        case .twitch:
            let destinationID = destination.id
            return TwitchChatProvider(destinationID: destinationID, channel: destination.chatChannel) {
                await PlatformService.validAccessToken(platform: .twitch, destinationID: destinationID)
            }
        case .youtube:
            let destinationID = destination.id
            return YouTubeChatProvider(destinationID: destinationID, liveChatID: destination.youTubeLiveChatID) { forceRefresh in
                await PlatformService.validAccessToken(platform: .youtube, destinationID: destinationID, forceRefresh: forceRefresh)
            }
        case .vk:
            return VKChatProvider(destinationID: destination.id, channelRaw: destination.chatChannel)
        case .custom:
            return CustomChatProvider(destinationID: destination.id, urlString: destination.customChatURLString)
        }
    }

    // MARK: Лента

    private func append(_ message: ChatMessage) {
        guard !seenMessageIDs.contains(message.id) else { return }
        seenMessageIDs.insert(message.id)
        messages.append(message)
        if messages.count > maxMessages {
            let dropCount = messages.count - maxMessages
            seenMessageIDs.subtract(messages.prefix(dropCount).map(\.id))
            messages.removeFirst(dropCount)
        }
        if seenMessageIDs.count > 4000 { seenMessageIDs = Set(messages.map(\.id)) }

        // Озвучка: только новые (не backlog) и, если выбрано, только в эфире.
        if settings.voiceEnabled, !message.isBacklog, (!settings.onlyWhileLive || isStreaming) {
            announcer.say(message: message)
        }
    }

    /// Ручная инъекция (кнопка демо-сообщения). Тестовое сообщение озвучивается
    /// и вне эфира, чтобы можно было проверить голос до настоящего стрима.
    func injectDemoMessage() {
        let wasStreaming = isStreaming
        isStreaming = true
        defer { isStreaming = wasStreaming }
        if let demo = providers[Self.demoDestinationID] as? DemoChatProvider {
            demo.emitOne()
        } else {
            let provider = DemoChatProvider(destinationID: Self.demoDestinationID)
            register(provider)
            provider.emitOne()
        }
    }

    // MARK: Отправка во все чаты

    /// Отправляет текст во все провайдеры, которые это умеют (Twitch по OAuth, YouTube по OAuth).
    /// VK/custom/демо — только чтение: попадают в отчёт как «пропущено».
    func sendToAll(text: String) async {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, isRunning else { return }
        var sent: [String] = []
        var skipped: [String] = []
        var failed: [String] = []
        for provider in providers.values {
            let name = provider.platform.displayName
            if provider.isReadOnly {
                skipped.append(name)
                continue
            }
            do {
                try await provider.send(text: clean)
                sent.append(name)
            } catch {
                failed.append("\(name): \(error.localizedDescription)")
            }
        }
        var parts: [String] = []
        if !sent.isEmpty { parts.append("Отправлено: \(sent.joined(separator: ", "))") }
        if !skipped.isEmpty { parts.append("Только чтение: \(skipped.joined(separator: ", "))") }
        if !failed.isEmpty { parts.append("Ошибки: \(failed.joined(separator: "; "))") }
        if parts.isEmpty { parts.append("Нет подключённых чатов для отправки") }
        lastSendReport = parts.joined(separator: " • ")
        AppLogger.shared.log("Единый чат, отправка: \(lastSendReport ?? "")", category: "chat")
    }

    // MARK: Озвучка — публичные переключатели для UI

    func setVoiceEnabled(_ enabled: Bool) {
        settings.voiceEnabled = enabled
        if !enabled { announcer.stopAll() }
    }

    func testSpeech() {
        announcer.configure(settings)
        if !settings.voiceEnabled { settings.voiceEnabled = true }
        announcer.say(text: "Проверка озвучки единого чата. Всё работает.")
    }
}
