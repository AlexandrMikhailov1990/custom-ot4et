import Foundation

/// Хранилище списка назначений: метаданные — в UserDefaults (JSON),
/// stream keys — только в Keychain (5.3). Не более 3 назначений (F-04).
@MainActor
final class DestinationStore: ObservableObject {
    @Published private(set) var destinations: [StreamDestination] = []

    private let defaultsKey = "destinations.v1"
    private let keychain = KeychainService.shared

    init() {
        load()
        if !UserDefaults.standard.bool(forKey: "didSeedDestinations") {
            seedIfEmpty()
            UserDefaults.standard.set(true, forKey: "didSeedDestinations")
        }
    }

    var enabledDestinations: [StreamDestination] {
        destinations.filter { $0.isEnabled }
    }

    func streamKey(for destination: StreamDestination) -> String? {
        keychain.load(account: destination.id.uuidString)
    }

    func hasStreamKey(for destination: StreamDestination) -> Bool {
        streamKey(for: destination) != nil
    }

    /// Полный publish-URL назначения с ключом из Keychain.
    func publishURL(for destination: StreamDestination) -> URL? {
        destination.publishURL(streamKey: streamKey(for: destination))
    }

    /// Добавить или обновить назначение. `streamKey == nil` — ключ не менять;
    /// пустая строка — удалить ключ из Keychain.
    func upsert(_ destination: StreamDestination, streamKey: String?) throws {
        if let index = destinations.firstIndex(where: { $0.id == destination.id }) {
            destinations[index] = destination
        } else {
            guard destinations.count < StreamDestination.maxActiveDestinations else {
                throw DestinationError.tooManyDestinations(limit: StreamDestination.maxActiveDestinations)
            }
            destinations.append(destination)
        }
        if let streamKey {
            if streamKey.isEmpty {
                keychain.delete(account: destination.id.uuidString)
            } else {
                try keychain.save(streamKey, account: destination.id.uuidString)
            }
        }
        persist()
    }

    func delete(_ destination: StreamDestination) {
        destinations.removeAll { $0.id == destination.id }
        keychain.delete(account: destination.id.uuidString)
        persist()
    }

    func setEnabled(_ enabled: Bool, for destination: StreamDestination) {
        guard let index = destinations.firstIndex(where: { $0.id == destination.id }) else { return }
        destinations[index].isEnabled = enabled
        persist()
    }

    /// Демо-назначения при первом запуске (ключ не задан — пользователь вводит сам).
    func seedIfEmpty() {
        guard destinations.isEmpty else { return }
        let demo = [
            StreamDestination(name: "Мой Twitch", platform: .twitch,
                              baseURLString: Platform.twitch.defaultBaseURL),
            StreamDestination(name: "Мой YouTube", platform: .youtube,
                              baseURLString: Platform.youtube.defaultBaseURL),
        ]
        destinations = demo
        persist()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([StreamDestination].self, from: data) else {
            return
        }
        destinations = decoded
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(destinations) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }
}
