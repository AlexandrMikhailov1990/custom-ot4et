import Foundation

/// Уровни нагрева устройства (F-06, риски §8). Отображаются из
/// `ProcessInfo.ThermalState` в StreamSession.
enum ThermalLevel {
    case nominal
    case fair
    case serious
    case critical
}

/// Адаптивное управление битрейтом кодера (F-06):
/// при падении пропускной способности сети битрейт ступенчато снижается,
/// при стабильной сети — медленно растёт обратно к пресету.
/// При перегреве битрейт снижается агрессивно.
struct AdaptiveBitrateController {
    let minBitrateBps: Int
    let maxBitrateBps: Int

    private(set) var currentBitrateBps: Int
    private var stableSeconds: TimeInterval = 0

    init(presetBitrateBps: Int, minBitrateBps: Int = 800_000) {
        self.maxBitrateBps = presetBitrateBps
        self.minBitrateBps = min(presetBitrateBps, minBitrateBps)
        self.currentBitrateBps = presetBitrateBps
    }

    /// - Parameters:
    ///   - measuredThroughputBps: измеренная исходящая пропускная способность
    ///     в пересчёте на один поток (суммарный egress / число активных назначений).
    ///   - elapsedSinceLastEvaluation: интервал с прошлого вызова (секунды).
    /// - Returns: новое целевое значение битрейта кодера.
    mutating func evaluate(measuredThroughputBps: Int, thermal: ThermalLevel,
                           elapsedSinceLastEvaluation: TimeInterval) -> Int {
        switch thermal {
        case .critical:
            currentBitrateBps = max(minBitrateBps, Int(Double(currentBitrateBps) * 0.5))
            stableSeconds = 0
            return currentBitrateBps
        case .serious:
            currentBitrateBps = max(minBitrateBps, Int(Double(currentBitrateBps) * 0.7))
            stableSeconds = 0
            return currentBitrateBps
        case .nominal, .fair:
            break
        }

        if measuredThroughputBps > 0 && Double(measuredThroughputBps) < Double(currentBitrateBps) * 0.75 {
            // Сеть не вытягивает текущий битрейт — снижаемся на 20%.
            currentBitrateBps = max(minBitrateBps, Int(Double(currentBitrateBps) * 0.8))
            stableSeconds = 0
        } else {
            stableSeconds += elapsedSinceLastEvaluation
            // 10 секунд стабильной сети — осторожно возвращаемся к пресету.
            // В состоянии .fair повышение блокируем.
            if stableSeconds >= 10, thermal == .nominal, currentBitrateBps < maxBitrateBps {
                currentBitrateBps = min(maxBitrateBps, Int(Double(currentBitrateBps) * 1.1))
                stableSeconds = 0
            }
        }
        return currentBitrateBps
    }

    /// Принудительно вернуть целевой битрейт к пресету (сброс после восстановления сети).
    mutating func resetToPreset() {
        currentBitrateBps = maxBitrateBps
        stableSeconds = 0
    }
}
