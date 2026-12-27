import Foundation

/// Политика экспоненциального переподключения RTMP (5.2):
/// задержка растёт x2 от 1с до потолка 15с, ±jitter, лимит попыток.
struct BackoffPolicy {
    var baseDelay: TimeInterval = 1.0
    var maxDelay: TimeInterval = 15.0
    var multiplier: Double = 2.0
    /// Доля джиттера: итоговая задержка ± jitterFactor * экспонента.
    var jitterFactor: Double = 0.2
    /// 0 = безлимитно. По ТЗ (5.2) — до 5 попыток.
    var maxAttempts: Int = 5
    /// Источник случайности в диапазоне 0..<1 — инъектируется в тестах.
    var randomUnit: () -> Double = { Double.random(in: 0..<1) }

    /// Задержка перед попыткой `attempt` (нумерация с 1).
    func delay(forAttempt attempt: Int) -> TimeInterval {
        let exponent = Double(max(0, attempt - 1))
        let exponential = min(maxDelay, baseDelay * pow(multiplier, exponent))
        let jitter = exponential * jitterFactor * (randomUnit() * 2 - 1)
        return max(0.1, min(maxDelay, exponential + jitter))
    }

    func shouldRetry(attempt: Int) -> Bool {
        maxAttempts == 0 || attempt <= maxAttempts
    }
}
