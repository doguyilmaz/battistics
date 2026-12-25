import Foundation

/// Turns sleep back on when a session could not. `LidSleepLease` tries its
/// rollback once and forgets it; without this, one stuck powerd would leave
/// the Mac unable to sleep, closed in a bag included.
public struct LidSleepRollback {
    private var delay: TimeInterval = 5

    public init() {}

    /// Seconds until the next attempt, or nil once sleep is on again.
    public mutating func attempt(sessionActive: Bool, read: () throws -> Bool,
                                 write: (Bool) throws -> Void) -> TimeInterval? {
        // A newer session needs the override; it is undone after that one.
        if sessionActive { return 60 }
        if (try? read()) == false { return nil }
        if (try? write(false)) != nil, (try? read()) == false { return nil }
        defer { delay = min(delay * 2, 600) }
        return delay
    }
}
