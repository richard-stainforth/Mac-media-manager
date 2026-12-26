import Foundation

public actor TMDBRateLimiter {
    private let maxTokens: Double
    private let refillPerSecond: Double
    private let maxRetries: Int
    private let maxRetryAfterSeconds: TimeInterval
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    private var tokens: Double
    private var lastRefill: Date
    private var pausedUntil: Date?
    private var consecutiveRateLimits: Int = 0

    public init(
        maxTokens: Double = 40,
        refillPerSecond: Double = 4.0,
        maxRetries: Int = 3,
        maxRetryAfterSeconds: TimeInterval = 60,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            guard seconds > 0 else { return }
            let nanoseconds = UInt64((seconds * 1_000_000_000).rounded(.up))
            try await Task.sleep(nanoseconds: nanoseconds)
        }
    ) {
        let safeMaxTokens = max(1, maxTokens)
        self.maxTokens = safeMaxTokens
        self.refillPerSecond = max(0.001, refillPerSecond)
        self.maxRetries = max(0, maxRetries)
        self.maxRetryAfterSeconds = max(0, maxRetryAfterSeconds)
        self.now = now
        self.sleep = sleep
        self.tokens = safeMaxTokens
        self.lastRefill = now()
    }

    public func acquire() async throws {
        while true {
            try Task.checkCancellation()
            let currentTime = now()
            refillTokens(at: currentTime)

            if let pauseEnd = pausedUntil {
                let remainingPause = pauseEnd.timeIntervalSince(currentTime)
                if remainingPause > 0 {
                    let wait = min(remainingPause, maxRetryAfterSeconds)
                    try await sleep(wait)
                    try Task.checkCancellation()
                    let afterSleep = now()
                    if afterSleep <= currentTime {
                        // Support deterministic tests whose injected sleep records delays without advancing now().
                        if pausedUntil == pauseEnd {
                            pausedUntil = nil
                        }
                        tokens = min(maxTokens, tokens + wait * refillPerSecond)
                        lastRefill = afterSleep
                    }
                    continue
                } else {
                    pausedUntil = nil
                }
            }

            if tokens >= 1.0 {
                tokens -= 1.0
                return
            }

            let wait = (1.0 - tokens) / refillPerSecond
            try await sleep(wait)
            try Task.checkCancellation()
            let afterSleep = now()
            if afterSleep <= currentTime {
                tokens = min(maxTokens, tokens + wait * refillPerSecond)
                lastRefill = afterSleep
            }
        }
    }

    public func recordRateLimit(retryAfterHeader: String?) {
        let currentTime = now()
        let parsed = Self.parseRetryAfter(retryAfterHeader, now: currentTime)
        applyRateLimit(delay: parsed, at: currentTime)
    }

    public func recordRateLimit(retryAfterSeconds: TimeInterval?) {
        let currentTime = now()
        applyRateLimit(delay: retryAfterSeconds, at: currentTime)
    }

    public func execute<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            try await acquire()
            do {
                let result = try await operation()
                consecutiveRateLimits = 0
                return result
            } catch let error as NetworkPolicyError {
                guard case let .httpStatus(429, retryAfterSeconds) = error, attempt < maxRetries else {
                    throw error
                }
                attempt += 1
                recordRateLimit(retryAfterSeconds: retryAfterSeconds)
            }
        }
    }

    public static func parseRetryAfter(_ header: String?, now: Date = Date()) -> TimeInterval? {
        guard let header else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let seconds = Double(trimmed), seconds.isFinite {
            return max(0, seconds)
        }

        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy"
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return max(0, date.timeIntervalSince(now))
            }
        }
        return nil
    }

    private func refillTokens(at currentTime: Date) {
        let elapsed = currentTime.timeIntervalSince(lastRefill)
        if elapsed > 0 {
            tokens = min(maxTokens, tokens + elapsed * refillPerSecond)
            lastRefill = currentTime
        }
    }

    private func applyRateLimit(delay: TimeInterval?, at currentTime: Date) {
        consecutiveRateLimits += 1
        let rawDelay: TimeInterval
        if let delay, delay.isFinite {
            rawDelay = max(0, delay)
        } else {
            let exponent = min(consecutiveRateLimits, 6)
            rawDelay = pow(2.0, Double(exponent))
        }
        let boundedDelay = min(rawDelay, maxRetryAfterSeconds)
        let target = currentTime.addingTimeInterval(boundedDelay)
        if let existing = pausedUntil {
            pausedUntil = max(existing, target)
        } else {
            pausedUntil = target
        }
    }
}
