import BattisticsCore
import Foundation
import IOKit
import IOKit.pwr_mgt

/// All lease state, file I/O and pmset calls belong to this serial queue.
final class LidSleepController: @unchecked Sendable {
    static let shared = LidSleepController()
    private let queue = DispatchQueue(label: "Battistics.lid-sleep")
    private let journal = URL(fileURLWithPath: "/var/db/com.doguyilmaz.Battistics.lid-sleep")
    private var lease: LidSleepLease!
    private var timer: DispatchSourceTimer?
    private var recoveryFailed = false

    private init() {
        queue.async { [self] in
            lease = LidSleepLease(
                read: { try SystemSleep.isDisabledSynchronously() },
                write: { [self] disabled in
                    let arguments = ["-a", "disablesleep", disabled ? "1" : "0"]
                    do { _ = try Self.pmset(arguments) } catch {
                        // The lease never replays a rollback, so one failed
                        // call would leave the Mac unable to sleep.
                        guard !disabled else { throw error }
                        _ = try Self.pmset(arguments)
                    }
                    Self.waitUntilApplied(disabled)
                    // Queued, so it runs after the lease has verified the
                    // write and dropped its session.
                    if !disabled { queue.async { self.sleepIfLidClosed(attempt: 0) } }
                },
                save: { [journal] record in
                    try record.encoded().write(to: journal, options: .atomic)
                },
                clear: { [journal] in
                    do { try FileManager.default.removeItem(at: journal) }
                    catch CocoaError.fileNoSuchFile { }
                })
            recover()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .distantFuture)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                _ = self.lease.expire()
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
                // A damaged record names no override to undo, and keeping it
                // would refuse every closed-lid session from now on.
                try FileManager.default.removeItem(at: journal)
            }
        } catch { recoveryFailed = true }
    }

    func acquire(owner: UUID, session: UUID, reply: @escaping @Sendable (Int32) -> Void) {
        queue.async { [self] in
            if recoveryFailed { recover() }
            guard !recoveryFailed else { reply(LidSleepLeaseResult.unavailable.rawValue); return }
            let result = lease.acquire(owner: owner, session: session)
            scheduleExpiry()
            reply(result.rawValue)
        }
    }

    func renew(owner: UUID, session: UUID, reply: @escaping @Sendable (Int32) -> Void) {
        queue.async { [self] in
            let result = lease.renew(owner: owner, session: session)
            scheduleExpiry()
            reply(result.rawValue)
        }
    }

    func release(owner: UUID, session: UUID, reply: @escaping @Sendable (Int32) -> Void) {
        queue.async { [self] in
            let result = lease.release(owner: owner, session: session)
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
            Self.waitUntilApplied(false)
            sleepIfLidClosed(attempt: 0)
            reply(0)
        }
    }

    /// Waits for the restore, so the process can exit right after.
    func shutdown() {
        queue.sync { _ = lease.shutdown() }
    }

    func disconnected(owner: UUID) {
        queue.async { [self] in
            _ = lease.disconnected(owner: owner)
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
    private static func waitUntilApplied(_ disabled: Bool) {
        for _ in 0..<40 {
            if (try? SystemSleep.isDisabledSynchronously()) == disabled { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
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
