import Foundation

/// Remembers which apps had Chromium/Electron accessibility switched on
/// (`AXManualAccessibility`) and allows it again only once `interval` has
/// passed. Setting it repeatedly makes the app rebuild its accessibility
/// tree and is known to load WindowServer.
struct ManualAccessibilityLimiter {
    let interval: TimeInterval
    private var enabledAt: [pid_t: Date] = [:]

    init(interval: TimeInterval = 60) {
        self.interval = interval
    }

    var trackedProcessCount: Int { enabledAt.count }

    /// True, and recorded, when `pid` has not been enabled within the
    /// interval. A clock that moved backwards counts as expired.
    mutating func shouldEnable(pid: pid_t, now: Date) -> Bool {
        enabledAt = enabledAt.filter { isFresh($0.value, now: now) }
        if let last = enabledAt[pid], isFresh(last, now: now) {
            return false
        }
        enabledAt[pid] = now
        return true
    }

    private func isFresh(_ date: Date, now: Date) -> Bool {
        let elapsed = now.timeIntervalSince(date)
        return elapsed >= 0 && elapsed < interval
    }
}
