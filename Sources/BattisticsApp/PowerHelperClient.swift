import AppKit
import BattisticsCore
import BattisticsRemote
import Foundation
import Observation
import Security
import ServiceManagement

/// Talks to the privileged helper, when one is installed.
///
/// Installing it is the "ask once, ever" path: the daemon runs as root under
/// launchd, so changes afterwards need no authorization at all. The app falls
/// back to `PowerAuthorization` when it is absent, which asks once per
/// session instead.
@MainActor
@Observable
final class PowerHelperClient {
    nonisolated private static let plistName = "com.doguyilmaz.Battistics.PowerHelper.plist"

    enum Failure: Error {
        case notConnected, unreachable, rejected(Int32), unknownLeaseStatus(Int32)
        /// Registered, but macOS will not run it until the user allows it in
        /// Login Items.
        case needsApproval
        case installFailed(domain: String, code: Int)
        /// An older helper still answers after re-registering it.
        case outdated
        /// This copy has no team signature, so launchd would refuse to run a
        /// helper registered from it.
        case unsignedBuild
    }

    /// A local Debug build is ad-hoc signed. Registering from one points
    /// launchd at a helper it kills on launch, and drops the installed
    /// copy's working registration on the way.
    static let isTeamSigned: Bool = {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
            SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
            SecCodeCopySigningInformation(
                staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
            let info = info as? [String: Any]
        else { return false }
        return info[kSecCodeInfoTeamIdentifier as String] != nil
    }()

    static var unsignedBuildMessage: String {
        String(localized: "This copy of Battistics is not signed with its Developer ID, so macOS will not run the power helper for it.")
    }

    private func requireTeamSignature() throws {
        guard Self.isTeamSigned else { throw Failure.unsignedBuild }
    }

    /// A continuation can only be resumed once, but three things race to do
    /// it here: the reply, the XPC error handler, and the timeout.
    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Int32, Error>?
        private var timeoutTask: Task<Void, Never>?

        init(_ continuation: CheckedContinuation<Int32, Error>) {
            self.continuation = continuation
        }

        func setTimeoutTask(_ task: Task<Void, Never>) {
            lock.lock()
            let completed = continuation == nil
            if !completed { timeoutTask = task }
            lock.unlock()
            if completed { task.cancel() }
        }

        private func take() -> CheckedContinuation<Int32, Error>? {
            lock.lock()
            let value = continuation
            continuation = nil
            let timeout = timeoutTask
            timeoutTask = nil
            lock.unlock()
            // An answered RPC has no remaining deadline work to wake for.
            timeout?.cancel()
            return value
        }

        func succeed(_ value: Int32) { take()?.resume(returning: value) }
        func fail(_ error: Error) { take()?.resume(throwing: error) }
    }

    /// A registered daemon that launchd never manages to spawn leaves the
    /// connection valid and simply never replies, so an error handler alone
    /// is not enough to avoid hanging forever. A warm call answers in about
    /// 50ms and a cold spawn in a few hundred, so this is a backstop rather
    /// than a wait anyone should ever see.
    private static let replyTimeout: Duration = .seconds(2)
    private static let probeTimeout: Duration = .seconds(1)
    private static let leaseTimeout: Duration = .seconds(8)
    /// launchd kills a helper that ignores its request to stop after 20 seconds.
    private static let unregisterWindow: Duration = .seconds(25)
    /// How long a re-registered helper gets to come up before giving up.
    private static let relaunchWindow: Duration = .seconds(8)
    private static let relaunchInterval: Duration = .milliseconds(500)

    private(set) var status: SMAppService.Status = .notRegistered
    /// Registered is not the same as running: a helper launchd cannot start
    /// leaves a service that exists and never answers.
    private(set) var isReachable = false
    /// Until a probe has actually finished, "not reachable" only means "not
    /// asked yet".
    private(set) var hasProbed = false
    /// Answering, but with an older build than this app ships: launchd kept
    /// the previous process alive through an update or rebuild. Power
    /// settings still work through it; closed-lid sessions need the current
    /// one.
    private(set) var isOutdated = false

    @ObservationIgnored private var connection: NSXPCConnection?
    @ObservationIgnored private var connectionID: UUID?
    @ObservationIgnored private var probeID: UUID?
    @ObservationIgnored private var leaseConnection: NSXPCConnection?
    @ObservationIgnored private var leaseSessionID: String?
    @ObservationIgnored private var activationObserver: NSObjectProtocol?
    @ObservationIgnored private var replacement: Task<Void, Error>?
    /// Can outlast the wait for it, and would take a newer registration with it.
    @ObservationIgnored private var removal: Task<Void, Error>?

    init() {
        // Also starts the reachability probe, which reading status alone would not.
        refreshStatus()
        // The user approves or revokes this in System Settings, which no
        // notification reports back. Re-reading when the app is activated
        // catches it the moment they return, without polling: SMAppService
        // has no observable status, and a timer would burn cycles forever to
        // notice something that changes once a year.
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshStatus() }
        }
        reregisterAfterUpdateIfNeeded()
    }

    /// Every Sparkle update replaces the helper executable, and Apple's own
    /// note is that a service "must be re-registered or it may not launch"
    /// when that happens. Left alone, someone who chose never to be asked
    /// quietly starts being asked again after an update, with nothing to
    /// explain why.
    ///
    /// Deliberately narrow: it only runs when the helper is already
    /// registered and approved, or when the app ended halfway through
    /// replacing one, so it can never be a first install. The version is
    /// recorded *before* the attempt, so a failure cannot retry on every
    /// launch. If it does fail, the pane's existing repair state takes over.
    private func reregisterAfterUpdateIfNeeded() {
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let defaults = UserDefaults.standard
        let isUnfinished = defaults.bool(forKey: Prefs.helperReplacementUnfinished) && status != .requiresApproval
        guard Self.isTeamSigned, isUnfinished
            || (status == .enabled && defaults.string(forKey: Prefs.helperRegisteredVersion) != current)
        else { return }
        defaults.set(current, forKey: Prefs.helperRegisteredVersion)
        startReplacement()
    }

    private func recordRegisteredVersion() {
        UserDefaults.standard.set(
            Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            forKey: Prefs.helperRegisteredVersion)
    }

    private var service: SMAppService {
        SMAppService.daemon(plistName: Self.plistName)
    }

    var isInstalled: Bool { status == .enabled }
    /// Installed *and* answering, which is what callers actually need.
    var canApply: Bool { isInstalled && isReachable }
    var isInstalledButSilent: Bool { isInstalled && hasProbed && !isReachable }
    /// Set up here before, yet macOS has no registration now: a failed
    /// replacement, or a Mac set up from another one's backup.
    var isRegistrationLost: Bool {
        (status == .notRegistered || status == .notFound)
            && UserDefaults.standard.string(forKey: Prefs.helperRegisteredVersion) != nil
    }
    /// Silent, outdated or lost: all are fixed by registering again.
    var needsRepair: Bool { isInstalledButSilent || (isInstalled && isOutdated) || isRegistrationLost }
    /// macOS wants the user to approve the daemon in Login Items first.
    var needsApproval: Bool { status == .requiresApproval }

    func refreshStatus() {
        // A replacement passes through "not registered" and reports its own result.
        guard replacement == nil else { return }
        readStatus()
        guard status == .enabled else { return }
        // Probed here, off the critical path, so a change never waits on a
        // timeout to discover the helper is dead.
        let id = UUID()
        probeID = id
        Task { await probeReachability(id: id) }
    }

    private func readStatus() {
        status = service.status
        guard status != .enabled else { return }
        probeID = nil
        isReachable = false
        isOutdated = false
        hasProbed = false
    }

    /// Waits out a replacement under way. Anything sent to the old helper,
    /// a closed-lid lease above all, would end with its process.
    func settle() async {
        _ = await replacement?.result
    }

    /// Re-reads only the registration, probing just when it changed. Cheap
    /// enough to call every second while someone is approving the helper.
    func refreshStatusIfChanged() {
        if service.status != status { refreshStatus() }
    }

    private func probeReachability(id: UUID) async {
        guard probeID == id, status == .enabled else { return }
        let build = await askBuild(timeout: Self.probeTimeout)
        guard probeID == id, status == .enabled else { return }
        record(build)
    }

    private enum BuildCheck { case current, outdated, silent }

    private func askBuild(timeout: Duration) async -> BuildCheck {
        let asked: NSXPCConnection
        do { asked = try activeConnection() } catch { return .silent }
        do {
            let code = try await send(timeout: timeout, on: asked) { proxy, done in
                proxy.version { @Sendable version in done(version == powerHelperBuild ? 0 : 1) }
            }
            return code == 0 ? .current : .outdated
        } catch Failure.unreachable where asked === leaseConnection {
            // A timeout only: the helper answers one connection at a time and
            // may be inside a pmset run. Invalidating a lease's connection
            // would end the closed-lid session.
            return isOutdated ? .outdated : .current
        } catch {
            // A connection made before launchd (re)started the daemon stays
            // dead. Drop it so the next question reaches the new process.
            if connection === asked {
                asked.invalidate()
                connection = nil
                connectionID = nil
            }
            return .silent
        }
    }

    private func record(_ build: BuildCheck) {
        isReachable = build != .silent
        isOutdated = build == .outdated
        hasProbed = true
    }

    /// Gets a current, answering helper for a closed-lid session, doing
    /// whatever is missing: installs it when absent, and re-registers one
    /// that is silent or older than this app, then waits for launchd to bring
    /// the new process up. Throws a `Failure` naming what is still missing.
    ///
    /// Runs only for an explicit closed-lid request. macOS still asks the
    /// user to allow a newly registered daemon in Login Items; that surfaces
    /// as `needsApproval`.
    func prepareForLidSleep() async throws {
        try requireTeamSignature()
        await settle()
        status = service.status
        if status == .requiresApproval { throw Failure.needsApproval }
        if status != .enabled {
            do {
                try install()
            } catch let failure as Failure {
                throw failure
            } catch {
                if needsApproval { throw Failure.needsApproval }
                let underlying = error as NSError
                throw Failure.installFailed(domain: underlying.domain, code: underlying.code)
            }
            if needsApproval { throw Failure.needsApproval }
        }
        let build = await askBuild(timeout: Self.replyTimeout)
        record(build)
        if build == .current { return }
        try await repair()
    }

    /// For requests from another device: uses a helper that is installed and
    /// current, and never installs or re-registers one. Only someone at the
    /// Mac may do that.
    func requireCurrent() async throws {
        await settle()
        status = service.status
        if status == .requiresApproval { throw Failure.needsApproval }
        guard status == .enabled else { throw Failure.unreachable }
        let build = await askBuild(timeout: Self.replyTimeout)
        record(build)
        switch build {
        case .current: return
        case .outdated: throw Failure.outdated
        case .silent: throw Failure.unreachable
        }
    }

    /// Re-registers the helper and waits for launchd to bring up the new
    /// process, so success means the current build is answering rather than
    /// that a registration call returned.
    func repair() async throws {
        try requireTeamSignature()
        try await startReplacement().value
    }

    @discardableResult
    private func startReplacement() -> Task<Void, Error> {
        if let replacement { return replacement }
        let task = Task {
            defer { replacement = nil }
            try await replace()
        }
        replacement = task
        return task
    }

    /// Apple: "If an app updates either the plist or the executable ... the
    /// SMAppService must be re-registered or it may not launch. It is
    /// recommended to also call unregister before re-registering." Every
    /// Sparkle update replaces the helper, so a registration made before one
    /// can end up pointing at a binary that no longer matches.
    ///
    /// Only the asynchronous `unregister` returns once the old process is
    /// gone. Registering sooner can fail, which would leave no helper at all.
    private func replace() async throws {
        probeID = nil
        connection?.invalidate()
        connection = nil
        UserDefaults.standard.set(true, forKey: Prefs.helperReplacementUnfinished)
        do {
            try await unregister()
        } catch is RemoteDeadline.Failure {
            // The next launch or repair goes on from here.
            readStatus()
            throw Failure.unreachable
        } catch {
            // Nothing was registered.
        }
        let registration = Result { try register() }
        UserDefaults.standard.removeObject(forKey: Prefs.helperReplacementUnfinished)
        do {
            try registration.get()
        } catch {
            if needsApproval { throw Failure.needsApproval }
            let underlying = error as NSError
            throw Failure.installFailed(domain: underlying.domain, code: underlying.code)
        }
        if needsApproval { throw Failure.needsApproval }
        var last = BuildCheck.silent
        let deadline = ContinuousClock.now + Self.relaunchWindow
        while ContinuousClock.now < deadline {
            last = await askBuild(timeout: Self.probeTimeout)
            if last == .current { break }
            try? await Task.sleep(for: Self.relaunchInterval)
        }
        record(last)
        switch last {
        case .current: return
        case .outdated: throw Failure.outdated
        case .silent: throw Failure.unreachable
        }
    }

    /// ServiceManagement's own codes. The enum in SMErrors.h starts at 2, so
    /// anything below it is a POSIX errno in SMAppService's domain — code 1
    /// is EPERM, which macOS returns for several unrelated reasons.
    enum RegistrationError: Int {
        case notPermitted = 1
        case internalFailure = 2
        case invalidSignature = 3
        case authorizationFailure = 4
        case toolNotValid = 5
        case jobNotFound = 6
        case serviceUnavailable = 7
        case jobPlistNotFound = 8
        case jobMustBeEnabled = 9
        case invalidPlist = 10
        case deniedByUser = 11
        case alreadyRegistered = 12
    }

    func install() throws {
        try requireTeamSignature()
        defer { refreshStatus() }
        try register()
    }

    private func unregister() async throws {
        let work = removal ?? Task {
            defer { removal = nil }
            try await SMAppService.daemon(plistName: Self.plistName).unregister()
        }
        removal = work
        try await RemoteDeadline.perform(until: .now + Self.unregisterWindow) { try await work.value }
    }

    private func register() throws {
        guard removal == nil else { throw Failure.unreachable }
        // The attempt itself can move the status — a denial recorded in
        // Login Items shows up here — so re-read before reporting.
        defer { readStatus() }
        do {
            try service.register()
            recordRegisteredVersion()
        } catch where (error as NSError).code == RegistrationError.alreadyRegistered.rawValue {
            // The state we wanted, not a failure.
        }
    }

    func remove() async throws {
        try requireTeamSignature()
        await settle()
        probeID = nil
        connection?.invalidate()
        connection = nil
        defer { refreshStatus() }
        // The asynchronous one, so setting the helper up again right after is safe.
        try await unregister()
        UserDefaults.standard.removeObject(forKey: Prefs.helperRegisteredVersion)
        UserDefaults.standard.removeObject(forKey: Prefs.helperReplacementUnfinished)
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func acquireLidSleepLease(
        _ sessionID: String, ifStillRequested: @escaping @MainActor () -> Bool
    ) async throws -> LidSleepLeaseResult {
        await settle()
        guard isInstalled else { throw Failure.notConnected }
        // Pin every lease operation to the endpoint that acquired it. A new
        // connection has a different helper-side identity and cannot renew it.
        let connection = try activeConnection()
        let version = try await send(timeout: Self.replyTimeout, on: connection) { proxy, done in
            proxy.version { @Sendable version in done(version == powerHelperBuild ? 0 : 1) }
        }
        guard version == 0 else { throw Failure.outdated }
        // stop() can run while the version RPC is suspended. Do not acquire
        // after cancellation, even briefly while waiting for cleanup.
        guard ifStillRequested() else { return .inactive }
        leaseConnection = connection
        leaseSessionID = sessionID
        return try await sendLease(sessionID: sessionID) { proxy, done in
            // Recheck at actual dispatch, after any intervening async boundary.
            guard ifStillRequested() else { done(LidSleepLeaseResult.inactive.rawValue); return }
            proxy.acquireLidSleepLease(sessionID, reply: done)
        }
    }

    func hasLidSleepLeaseSession(_ sessionID: String) -> Bool {
        leaseSessionID == sessionID && leaseConnection != nil
    }

    func renewLidSleepLease(_ sessionID: String) async throws -> LidSleepLeaseResult {
        try await sendLease(sessionID: sessionID) { proxy, done in
            proxy.renewLidSleepLease(sessionID, reply: done)
        }
    }

    func releaseLidSleepLease(_ sessionID: String) async throws -> LidSleepLeaseResult {
        defer {
            if leaseSessionID == sessionID {
                leaseSessionID = nil
                leaseConnection = nil
            }
        }
        return try await sendLease(sessionID: sessionID) { proxy, done in
            proxy.releaseLidSleepLease(sessionID, reply: done)
        }
    }

    private func sendLease(
        sessionID: String,
        _ body: @escaping (PowerHelperProtocol, @escaping @Sendable (Int32) -> Void) -> Void
    ) async throws -> LidSleepLeaseResult {
        guard leaseSessionID == sessionID, let leaseConnection else { throw Failure.notConnected }
        let code = try await send(timeout: Self.leaseTimeout, on: leaseConnection, body)
        guard let result = LidSleepLeaseResult(rawValue: code) else {
            throw Failure.unknownLeaseStatus(code)
        }
        return result
    }

    // MARK: - Applying

    /// Sends the change as enumerated codes. No argument vector crosses the
    /// connection; the daemon rebuilds it from cases it validated itself.
    func apply(_ change: PowerChange) async throws {
        // The helper permits five seconds plus bounded termination cleanup.
        let code = try await send(timeout: Self.leaseTimeout) { proxy, done in
            switch change {
            case .lowPowerMode(let setting):
                proxy.setLowPowerMode(setting.wireCode, reply: done)
            case .energyMode(let mode):
                proxy.setEnergyMode(mode.rawValue, reply: done)
            case .sleepTimer(let timer, let interval, let source):
                proxy.setSleepTimer(
                    timer.wireCode, minutes: interval.rawValue, source: source.wireCode,
                    reply: done)
            case .allowSleep:
                proxy.allowSleep(reply: done)
            }
        }
        guard code == 0 else { throw Failure.rejected(code) }
    }

    /// The reply and error blocks are marked `@Sendable` deliberately.
    ///
    /// XPC invokes them on a background queue, but a plain closure written
    /// inside this `@MainActor` type inherits that isolation, so Swift emits
    /// an isolation assertion that trips the instant XPC calls back — a
    /// guaranteed crash rather than a race. A `@Sendable` closure does not
    /// inherit isolation, so no check is emitted; `ResumeOnce` is what makes
    /// that safe, since it is the only shared state they touch.
    private func send(
        timeout: Duration,
        on pinnedConnection: NSXPCConnection? = nil,
        _ body: @escaping (PowerHelperProtocol, @escaping @Sendable (Int32) -> Void) -> Void
    ) async throws -> Int32 {
        let connection = try pinnedConnection ?? activeConnection()
        return try await withCheckedThrowingContinuation { continuation in
            let once = ResumeOnce(continuation)
            // remoteObjectProxy (no handler) drops messages silently when the
            // service is not answering, which reads as the app doing nothing.
            guard
                let proxy = connection.remoteObjectProxyWithErrorHandler({ @Sendable error in
                    once.fail(error)
                }) as? PowerHelperProtocol
            else {
                once.fail(Failure.notConnected)
                return
            }
            let timeoutTask = Task {
                do { try await Task.sleep(for: timeout) }
                catch { return }
                once.fail(Failure.unreachable)
            }
            once.setTimeoutTask(timeoutTask)
            body(proxy) { @Sendable value in once.succeed(value) }
        }
    }

    private func activeConnection() throws -> NSXPCConnection {
        if connection == nil {
            let new = NSXPCConnection(
                machServiceName: powerHelperMachServiceName, options: .privileged)
            new.remoteObjectInterface = NSXPCInterface(with: PowerHelperProtocol.self)
            let id = UUID()
            connectionID = id
            new.invalidationHandler = { [weak self] in
                Task { @MainActor in
                    guard let self, self.connectionID == id else { return }
                    self.connection = nil
                    self.connectionID = nil
                }
            }
            new.interruptionHandler = { [weak self] in
                Task { @MainActor in
                    guard let self, self.connectionID == id else { return }
                    self.connection = nil
                    self.connectionID = nil
                }
            }
            new.resume()
            connection = new
        }
        guard let connection else { throw Failure.notConnected }
        return connection
    }
}
