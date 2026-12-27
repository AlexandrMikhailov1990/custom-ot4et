import AVFoundation
import Foundation

/// Голосовая озвучка входящих сообщений единого чата (AVSpeechSynthesizer).
/// Очередь произношения: сообщения не перебивают друг друга, донатные
/// (SuperChat) вставляются перед обычными. Отключается мгновенно:
/// `setEnabled(false)` останавливает текущую фразу и очищает очередь.
///
/// Озвучка локальная — слышна стримеру на iPhone (в наушниках/динамике).
/// В аудиопоток эфира TTS НЕ подмешивается.
@MainActor
final class ChatSpeechAnnouncer: NSObject, ObservableObject {
    @Published private(set) var isSpeaking = false
    /// Сколько сообщений ждёт в очереди (не считая произносимого).
    @Published private(set) var queuedCount = 0

    private let synthesizer = AVSpeechSynthesizer()
    private var pending: [(text: String, priority: Int)] = []
    private var settings = ChatSettings()
    private var enabledFlag = false
    private var maxQueue = 20

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    var isEnabled: Bool { enabledFlag }

    func configure(_ newSettings: ChatSettings) {
        settings = newSettings
        if !newSettings.voiceEnabled {
            stopAll()
        }
        enabledFlag = newSettings.voiceEnabled
    }

    func setEnabled(_ enabled: Bool) {
        enabledFlag = enabled
        if !enabled { stopAll() }
    }

    /// Поставить сообщение чата в очередь озвучки.
    func say(message: ChatMessage) {
        guard enabledFlag, !message.isBacklog else { return }
        guard let text = ChatSpeechText.make(author: message.author,
                                             text: message.text,
                                             announceAuthor: settings.announceAuthor,
                                             skipCommands: settings.skipCommands) else { return }
        let priority = message.kind == .donation ? 1 : 0
        enqueue(text, priority: priority)
    }

    /// Произвольная фраза (кнопка «Проверить озвучку» в настройках).
    func say(text: String) {
        let cleaned = ChatSpeechText.clean(text: text, maxLength: 280)
        guard !cleaned.isEmpty else { return }
        enqueue(cleaned, priority: 1)
    }

    func stopAll() {
        pending.removeAll()
        queuedCount = 0
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
    }

    /// Пропустить ожидающие сообщения (текущее доиграет).
    func skipQueue() {
        pending.removeAll()
        queuedCount = 0
    }

    // MARK: Очередь

    private func enqueue(_ text: String, priority: Int) {
        if pending.count >= maxQueue {
            // Очередь переполнена чат-спамом: выбрасываем самое старое обычное сообщение.
            if let index = pending.firstIndex(where: { $0.priority == 0 }) {
                pending.remove(at: index)
            } else {
                pending.removeFirst()
            }
        }
        if priority > 0 {
            // Донаты — перед обычными, но после уже произносимого.
            let insertAt = pending.firstIndex(where: { $0.priority == 0 }) ?? pending.endIndex
            pending.insert((text, priority), at: insertAt)
        } else {
            pending.append((text, priority))
        }
        queuedCount = pending.count
        speakNextIfIdle()
    }

    private func speakNextIfIdle() {
        guard !synthesizer.isSpeaking, !pending.isEmpty, enabledFlag else { return }
        let next = pending.removeFirst()
        queuedCount = pending.count
        let utterance = AVSpeechUtterance(string: next.text)
        utterance.rate = Float(settings.voiceRate)
        utterance.pitchMultiplier = 1.0
        utterance.voice = Self.bestVoice(languageCode: settings.voiceLanguageCode,
                                         genderRaw: settings.voiceGenderRaw)
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    /// Лучший доступный голос: указанный язык → префикс языка → язык сообщения не знаем,
    /// поэтому ru-* → default. Качество: premium > enhanced > default.
    static func bestVoice(languageCode: String, genderRaw: String) -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices()
        let gender: AVSpeechSynthesisVoiceGender? = switch genderRaw {
        case "feminine": AVSpeechSynthesisVoiceGender.feminine
        case "masculine": AVSpeechSynthesisVoiceGender.masculine
        default: nil
        }
        func pick(from candidates: [AVSpeechSynthesisVoice]) -> AVSpeechSynthesisVoice? {
            let pool = gender.map { g in candidates.filter { $0.gender == g && $0.gender != .unspecified } }
            let base = (pool?.isEmpty == false ? pool! : candidates)
            for quality in [AVSpeechSynthesisVoiceQuality.premium, .enhanced, .default] {
                if let voice = base.first(where: { $0.quality == quality }) { return voice }
            }
            return base.first
        }
        if let exact = pick(from: voices.filter { $0.language == languageCode }) { return exact }
        let prefix = String(languageCode.prefix(2))
        if let byPrefix = pick(from: voices.filter { $0.language.hasPrefix(prefix) }) { return byPrefix }
        return AVSpeechSynthesisVoice(language: languageCode)
    }
}

extension ChatSpeechAnnouncer: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isSpeaking = false
            self.speakNextIfIdle()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isSpeaking = false
            self.speakNextIfIdle()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didStart utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in self?.isSpeaking = true }
    }
}
