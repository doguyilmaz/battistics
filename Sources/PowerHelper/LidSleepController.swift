import BattisticsCore
import Foundation
import IOKit
import IOKit.pwr_mgt

/// All lease state, file I/O and pmset calls belong to this serial queue.
final class LidSleepController: @unchecked Sendable {
    static let shared = LidSleepController()
    private let queue = DispatchQueue(label: "Battistics.lid-sleep")
    private let journal = URL(fileURLWithPath: "/var/db/com.doguyilmaz.Battistics.lid-sleep")
    /// Exists from before this helper turns sleep off until it is confirmed
    /// on again. Whatever ends a session early, a crash included, the
    /// override is still known to be this helper's to undo.
    private let pendingRollback = URL(fileURLWithPath: "/var/db/com.doguyilmaz.Battistics.lid-sleep-rollback")
    private var lease: LidSleepLease!
    private var timer: DispatchSourceTimer?
    private var recoveryFailed = false
    private var rollback: LidSleepRollback?

    private init() {
        queue.async { [self] in
            lease = LidSleepLease(
                read: { try SystemSleep.isDisabledSynchronously() },
                write: { [self] disabled in
                    if disabled { try Data().write(to: pendingRollback) }
                    do { try setSleepDisabled(disabled) } catch {
                        // Also for a failed attempt to turn sleep off, which
                        // powerd may still apply late.
                        do { try setSleepDisabled(false) } catch {
                            startRollback(after: 5)
                            throw error
                        }
                        if disabled { throw error }
                    }
                },
                save: { [journal] record in
                    try record.encoded().write(to: journal, options: .atomic)
                },
                clear: { [journal] in
                    do { try FileManager.default.removeItem(at: journal) }
                    catch CocoaError.fileNoSuchFile { }
                })
            recover()
            // Written even when sleep reads as on: powerd may still be about
            // to apply what the earlier process asked for.
            if rollback == nil, FileManager.default.fileExists(atPath: pendingRollback.path) {
                if (try? setSleepDisabled(false)) != nil { endRollback() } else { startRollback(after: 5) }
            }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .distantFuture)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                _ = self.lease.expire()
                self.settleOverride()
                self.scheduleExpiry()
            }
            timer.resume()
            self.timer = timer
        }
    }

    /// Ends what an earlier helper process left behind.
    private func recover() {
        recoveryFailed = false
        guard FileManager.default.fileExists(atPath: journal.path) else { return }
        do {
            let data = try Data(contentsOf: journal)
            if let record = try? LidSleepLeaseJournal.decode(data) {
                // The lease itself blocks new acquisition if it cannot
                // durably retire a record. A safely retired transient read
                // failure must not prohibit a later explicit user session.
                _ = lease.recover(journal: record)
            } else {
                // Keeping it would refuse every closed-lid session from now
                // on. `pendingRollback` says whether the override is ours.
                try FileManager.default.removeItem(at: journal)
            }
        } catch { recoveryFailed = true }
    }

    private func setSleepDisabled(_ disabled: Bool) throws {
        _ = try Self.pmset(["-a", "disablesleep", disabled ? "1" : "0"])
        guard Self.waitUntilApplied(disabled) else { throw CocoaError(.fileWriteUnknown) }
        guard !disabled else { return }
        // Queued, so it runs after the lease has verified the write and
        // dropped its session.
        queue.async { self.sleepIfLidClosed(attempt: 0) }
    }

    /// The lease gives up on an override it cannot read or verify. One that
    /// may still be on without a session is undone here.
    private func settleOverride() {
        guard lease.expirationDate == nil, rollback == nil,
              FileManager.default.fileExists(atPath: pendingRollback.path) else { return }
        if (try? SystemSleep.isDisabledSynchronously()) == false { endRollback() } else { startRollback(after: 0) }
    }

    private func startRollback(after seconds: TimeInterval) {
        guard rollback == nil else { return }
        rollback = LidSleepRollback()
        try? Data().write(to: pendingRollback)
        continueRollback(after: seconds)
    }

    private func continueRollback(after seconds: TimeInterval) {
        queue.asyncAfter(deadline: .now() + seconds) { [self] in
            guard var attempt = rollback else { return }
            var isWritten = false
            let next = attempt.attempt(sessionActive: lease.expirationDate != nil,
                                       read: { try SystemSleep.isDisabledSynchronously() },
                                       write: { try setSleepDisabled($0); isWritten = true })
            if let next {
                rollback = attempt
                continueRollback(after: next)
                return
            }
            endRollback()
            // powerd can apply an earlier write late, and nothing asked for
            // the closed lid's sleep then.
            if !isWritten { sleepIfLidClosed(attempt: 0) }
        }
    }

    private func endRollback() {
        rollback = nil
        try? FileManager.default.removeItem(at: pendingRollback)
    }

    func acquire(owner: UUID, session: UUID, reply: @escaping @Sendable (Int32) -> Void) {
        queue.async { [self] in
            if recoveryFailed { recover() }
            guard !recoveryFailed else { reply(LidSleepLeaseResult.unavailable.rawValue); return }
            let result = lease.acquire(owner: owner, session: session)
            settleOverride()
            scheduleExpiry()
            reply(result.rawValue)
        }
    }

    func renew(owner: UUID, session: UUID, reply: @escaping @Sendable (Int32) -> Void) {
        queue.async { [self] in
            let result = lease.renew(owner: owner, session: session)
            settleOverride()
            scheduleExpiry()
            reply(result.rawValue)
        }
    }

    func release(owner: UUID, session: UUID, reply: @escaping @Sendable (Int32) -> Void) {
        queue.async { [self] in
            let result = lease.release(owner: owner, session: session)
            settleOverride()
            scheduleExpiry()
            reply(result.rawValue)
        }
    }

    func allowSleep(reply: @escaping @Sendable (Int32) -> Void) {
        queue.async { [self] in
            guard lease.expirationDate == nil else { reply(EBUSY); return }
            do {
                _ = try Self.pmset(["-a", "disablesleep", "0"])
            } catch BoundedCommand.Failure.unsuccessfulExit(let status) {
                reply(status); return
            } catch {
                reply(EIO); return
            }
            if Self.waitUntilApplied(false) { endRollback() }
            sleepIfLidClosed(attempt: 0)
            reply(0)
        }
    }

    /// Waits for the restore, so the process can exit right after.
    func shutdown() {
        // launchd allows 20 seconds, the wait for the queue included, and one
        // attempt can take seven. What is cut off stays in `pendingRollback`.
        let deadline = Date().addingTimeInterval(10)
        queue.sync {
            _ = lease.shutdown()
            settleOverride()
            // A removed helper has no next process to go on with it.
            while rollback != nil, Date() < deadline {
                if (try? setSleepDisabled(false)) != nil {
                    endRollback()
                    // The one it queued would not run before the exit.
                    sleepIfLidClosed(attempt: 0)
                } else {
                    Thread.sleep(forTimeInterval: 0.5)
                }
            }
        }
    }

    func disconnected(owner: UUID) {
        queue.async { [self] in
            _ = lease.disconnected(owner: owner)
            settleOverride()
            scheduleExpiry()
        }
    }

    private func scheduleExpiry() {
        guard let deadline = lease.expirationDate else {
            timer?.schedule(deadline: .distantFuture)
            return
        }
        // Lease dates use wall time; use the same clock for the one-shot so
        // a clock correction cannot leave an already-expired lease waiting.
        timer?.schedule(wallDeadline: .now() + max(0, deadline.timeIntervalSinceNow),
                        leeway: .milliseconds(250))
    }

    /// Turning sleep back on does not make the kernel look at the lid again:
    /// it evaluates clamshell sleep on lid and power events, and a sleep it
    /// refused while the override was on is never retried. Without this, a
    /// session that ends with the lid shut leaves the Mac running in the bag
    /// until the battery dies. Asks for the sleep the lid would have caused,
    /// and only when the kernel says the lid wants it, so clamshell use with
    /// an external display and power is left alone.
    private func sleepIfLidClosed(attempt: Int) {
        // A session acquired since then owns the lid again.
        guard lease.expirationDate == nil, Clamshell.read().map { $0.isClosed && $0.closingSleeps } == true,
              (try? SystemSleep.isDisabledSynchronously()) == false else { return }
        // Refused while powerd is still applying the setting. Retry briefly
        // rather than leave the Mac awake on a race.
        guard Self.requestSleep() == Self.notPermitted, attempt < 10 else { return }
        queue.asyncAfter(deadline: .now() + .milliseconds(500)) { [self] in
            sleepIfLidClosed(attempt: attempt + 1)
        }
    }

    /// pmset stores the setting and returns; powerd hands it to the kernel a
    /// moment later. The lease reads back right after writing and would take
    /// the old value for someone else's change, so give powerd up to two
    /// seconds to catch up before it looks.
    private static func waitUntilApplied(_ disabled: Bool) -> Bool {
        let deadline = Date().addingTimeInterval(2)
        repeat {
            if (try? SystemSleep.isDisabledSynchronously()) == disabled { return true }
            Thread.sleep(forTimeInterval: 0.05)
        } while Date() < deadline
        return false
    }

    /// `kIOReturnNotPermitted`, which Swift cannot import: it is built from
    /// function-like macros.
    private static let notPermitted = IOReturn(bitPattern: 0xE000_02E2)

    private static func requestSleep() -> IOReturn? {
        let connection = IOPMFindPowerManagement(kIOMainPortDefault)
        guard connection != IO_OBJECT_NULL else { return nil }
        defer { IOServiceClose(connection) }
        return IOPMSleepSystem(connection)
    }

    private static func pmset(_ arguments: [String]) throws -> String {
        let data = try BoundedCommand.runSynchronously(
            executable: PowerSettingsWriter.executable, arguments: arguments,
            timeout: 5, maximumOutputBytes: 16_384)
        return String(decoding: data, as: UTF8.self)
    }
}
