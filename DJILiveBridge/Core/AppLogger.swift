import Foundation

/// Лёгкий in-memory логгер с кольцевым буфером и экспортом в файл (F-11 «Экспорт логов»).
/// Секреты в лог не пишутся: для URL используйте `redacted(url:)`.
final class AppLogger: @unchecked Sendable {
    static let shared = AppLogger()

    private let lock = NSLock()
    private let capacity = 2000
    private var lines: [String] = []
    private let dateFormatter: DateFormatter

    private init() {
        dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "HH:mm:ss.SSS"
        dateFormatter.timeZone = TimeZone.current
    }

    func log(_ message: String, category: String = "app") {
        lock.lock()
        defer { lock.unlock() }
        let line = "[\(dateFormatter.string(from: Date()))][\(category)] \(message)"
        lines.append(line)
        if lines.count > capacity {
            lines.removeFirst(lines.count - capacity)
        }
        #if DEBUG
        print(line)
        #endif
    }

    func exportText() -> String {
        lock.lock()
        defer { lock.unlock() }
        return lines.joined(separator: "\n")
    }

    /// Файл для ShareLink в настройках (F-11).
    func exportFileURL() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("djilivebridge-logs.txt")
        try? exportText().write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Маскирует последнюю компоненту пути URL (обычно это stream key).
    static func redacted(urlString: String) -> String {
        guard let url = URL(string: urlString) else { return "<invalid-url>" }
        var components = url.pathComponents
        if components.count > 1 {
            components[components.count - 1] = "••••"
        }
        var result = "\(url.scheme ?? "")://\(url.host ?? "")"
        // pathComponents[0] == "/" — без фильтрации join даёт двойной слэш («//app»).
        let path = components.filter { $0 != "/" }.joined(separator: "/")
        if !path.isEmpty, path != "/" {
            result += path.hasPrefix("/") ? path : "/" + path
        }
        return result
    }
}
