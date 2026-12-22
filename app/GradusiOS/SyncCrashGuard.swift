import Foundation

/// Tracks consecutive processes that began applying a sync and never reached
/// a normal outcome, backed by one integer plus an in-progress mark.
final class SyncCrashGuard: @unchecked Sendable {
    static let interruptedLaunchThreshold = 3
    static let interruptedCountKey = "syncCrashGuardInterruptedCount"
    static let syncInProgressKey = "syncCrashGuardSyncInProgress"

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var activeSyncs = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.bool(forKey: Self.syncInProgressKey) {
            let count = defaults.integer(forKey: Self.interruptedCountKey) + 1
            defaults.set(count, forKey: Self.interruptedCountKey)
            defaults.set(false, forKey: Self.syncInProgressKey)
        }
    }

    var interruptedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return defaults.integer(forKey: Self.interruptedCountKey)
    }

    var hasSyncInProgress: Bool {
        lock.lock()
        defer { lock.unlock() }
        return defaults.bool(forKey: Self.syncInProgressKey)
    }

    func begin() {
        lock.lock()
        activeSyncs += 1
        defaults.set(true, forKey: Self.syncInProgressKey)
        lock.unlock()
    }

    func end() {
        lock.lock()
        if activeSyncs > 0 {
            activeSyncs -= 1
        }
        guard activeSyncs == 0 else {
            lock.unlock()
            return
        }
        defaults.set(false, forKey: Self.syncInProgressKey)
        defaults.set(0, forKey: Self.interruptedCountKey)
        lock.unlock()
    }

    /// iOS background suspension/expiration is not a crash, so clear the mark without counting it.
    func clearMarkIfNoSyncRunning() {
        lock.lock()
        if activeSyncs == 0 {
            defaults.set(false, forKey: Self.syncInProgressKey)
        }
        lock.unlock()
    }

    func clearMarkForBackgroundExpiration() {
        lock.lock()
        defaults.set(false, forKey: Self.syncInProgressKey)
        lock.unlock()
    }

    func resetCount() {
        lock.lock()
        defaults.set(0, forKey: Self.interruptedCountKey)
        lock.unlock()
    }
}
