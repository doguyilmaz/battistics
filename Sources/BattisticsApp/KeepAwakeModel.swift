import AppKit
import BattisticsCore
import BattisticsRemote
import Foundation
import Observation
import SwiftUI

/// Owns the live keep-awake assertion, deadline, and protection lifecycle.
/// AppModel feeds battery readings to the safety monitor independently of UI.
@MainActor
@Observable
final class KeepAwakeModel {
    private enum StartFailure: Error { case protection(KeepAwakeSafetyPolicy.Event) }
    let safety: KeepAwakeSafetyMonitor
    private(set) var session: KeepAwakeSession?
    private(set) var sessionName: String?
    private(set) var sessionOrigin: RemoteStatus.Origin = .manual
    private(set) var lastEnd: RemoteStatus.LastEnd?

    @ObservationIgnored private let assertion = WakeAssertion()
    @ObservationIgnored private var expiryTask: Task<Void, Never>?

    var isActive: Bool { session != nil }

    private(set) var isChanging = false
    private(set) var errorMessage: String?
    private(set) var isStoppedReasonInformational = false
    @ObservationIgnored private let helper: PowerHelperClient
    @ObservationIgnored private var leaseTask: Task<Void, Never>?
    @ObservationIgnored private var sessionID: String?
    @ObservationIgnored var onOwnershipReleased: ((String) -> Void)?
    var sessionIdentifier: String? { sessionID }
    var isAwaitingHelperApproval: Bool { approvalTask != nil }
    @ObservationIgnored private var reconcilingSessionID: String?
    @ObservationIgnored private let notice = KeepAwakeNoticeController()
    @ObservationIgnored private var activationObserver: NSObjectProtocol?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var relaunchObserver: NSObjectProtocol?
    /// Waits, bounded, for the user to allow the helper in Login Items, then
    /// starts the closed-lid session they asked for.
    private var approvalTask: Task<Void, Never>?
    /// Keeps App Nap from stretching the renewal timer past the helper's
    /// 45-second lease while the lid is shut and nothing of ours is visible.
    @ObservationIgnored private var renewalActivity: NSObjectProtocol?

    var mode: KeepAwakeMode {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: Prefs.keepAwakeMode)
            if let session, session.mode != mode {
                if mode == .lidClosed { switchToLidClosed(session) } else { restart(session, as: mode) }
            } else if mode != .lidClosed, approvalTask != nil {
                // Nothing left to wait for once closed-lid is no longer wanted.
                cancelApprovalWait()
                errorMessage = nil
            }
        }
    }

    var duration: KeepAwakeDuration {
        didSet {
            UserDefaults.standard.set(duration.rawValue, forKey: Prefs.keepAwakeDuration)
            if let session, session.duration != duration { retime(session, to: duration) }
        }
    }

    /// Automation does not overwrite the user's next-session defaults. Pickers
    /// still show the actual running mode and let the user take over explicitly.
    var displayedMode: KeepAwakeMode {
        get { session?.mode ?? mode }
        set { mode = newValue }
    }

    var displayedDuration: KeepAwakeDuration {
        get { session?.duration ?? duration }
        set { duration = newValue }
    }

    /// A closed-lid session started from a phone runs in a bag with nobody
    /// watching, however long it was set for.
    static func isUnattended(origin: RemoteStatus.Origin?, mode: KeepAwakeMode) -> Bool {
        origin == .phone && mode == .lidClosed
    }

    init(helper: PowerHelperClient) {
        self.helper = helper
        safety = KeepAwakeSafetyMonitor(notice: notice)
        mode = KeepAwakeMode(rawValue: UserDefaults.standard.string(forKey: Prefs.keepAwakeMode) ?? "") ?? .displayOn
        duration = KeepAwakeDuration(rawValue: UserDefaults.standard.integer(forKey: Prefs.keepAwakeDuration)) ?? .indefinite
        safety.isUnattended = { [weak self] in
            guard let self, let session = self.session else { return false }
            return Self.isUnattended(origin: self.sessionOrigin, mode: session.mode)
        }
        safety.stopSession = { [weak self] in self?.stop() }
        safety.onStop = { [weak self] event in
            guard let self else { return }
            let id = self.sessionID ?? UUID().uuidString
            self.stop(reason: event == .thermalStop ? .thermal : .battery)
            self.showSafetyReason(event, id: id)
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async { self?.reconcileAfterWakeOrActivation() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async { self?.reconcileAfterWakeOrActivation() }
        }
        // Synchronous: the process quits right after Sparkle posts this.
        relaunchObserver = NotificationCenter.default.addObserver(
            forName: .battisticsWillRelaunchForUpdate, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveForRelaunch() }
        }
        resumeAfterUpdate()
    }

    @discardableResult
    func start(profile: KeepAwakeProfile) -> Task<Void, Never>? {
        guard !isActive, !isChanging, !isAwaitingHelperApproval else { return nil }
        return start(mode: profile.mode, duration: profile.duration, name: profile.title, origin: .profile)
    }

    @discardableResult
    func start(mode: KeepAwakeMode, duration: KeepAwakeDuration, now: Date = Date(),
               id: String = UUID().uuidString, allowHelperSetup: Bool = true, name: String? = nil,
               origin: RemoteStatus.Origin = .manual,
               continuing previous: KeepAwakeSession? = nil,
               authorizing isAuthorized: @escaping @MainActor () -> Bool = { true }) -> Task<Void, Never>? {
        guard !isChanging else { return nil }
        let unattended = Self.isUnattended(origin: origin, mode: mode)
        if let event = safety.blockingEvent(unattended: unattended) {
            let wasActive = isActive
            if wasActive { stop(reason: event == .thermalStop ? .thermal : .battery) }
            showSafetyReason(event, id: UUID().uuidString, starting: !wasActive)
            return nil
        }
        cancelApprovalWait()
        let previousLeaseID = session?.mode == .lidClosed ? sessionID : nil
        // Switching modes keeps the running assertion until the new one is
        // taken: the helper can need seconds, and a Mac whose idle timer has
        // already run out would sleep in between.
        clearLocalSession(keepingAssertion: previous != nil)
        sessionID = id
        isChanging = true
        errorMessage = nil
        isStoppedReasonInformational = false
        notice.dismiss()
        return Task {
            defer {
                isChanging = false
                // A safety stop may immediately start async lease cleanup.
                // Do not overwrite that cleanup's busy state afterward.
                if sessionID == id, session != nil { safety.startSession() }
            }
            var releasingPrevious = previousLeaseID != nil
            do {
                guard isAuthorized(), !Task.isCancelled else { throw CancellationError() }
                if let previousLeaseID {
                    let result = try await helper.releaseLidSleepLease(previousLeaseID)
                    guard result == .success || result == .inactive else {
                        stopAfterLeaseFailure(result, sessionID: id, releaseFailed: true)
                        return
                    }
                    guard sessionID == id else { return }
                    releasingPrevious = false
                }
                guard sessionID == id else { return }
                if mode == .lidClosed {
                    if allowHelperSetup { try await helper.prepareForLidSleep() }
                    guard sessionID == id else { return }
                    guard isAuthorized(), !Task.isCancelled else { throw CancellationError() }
                    let result = try await helper.acquireLidSleepLease(id) { [weak self] in
                        self?.sessionID == id && isAuthorized()
                    }
                    guard sessionID == id else {
                        if result == .success {
                            _ = await cleanUpAcquisition(sessionID: id)
                        } else if result != .inactive {
                            showStoppedReason(result, sessionID: id)
                        }
                        return
                    }
                    guard result == .success else {
                        stopAfterLeaseFailure(result, sessionID: id)
                        return
                    }
                }
                // Authorization can take long enough for charge or thermal
                // conditions to change. Recheck before creating the assertion.
                guard isAuthorized(), !Task.isCancelled else { throw CancellationError() }
                if let event = safety.blockingEvent(unattended: unattended) { throw StartFailure.protection(event) }
                let new = previous?.switching(to: mode) ?? KeepAwakeSession(mode: mode, duration: duration, startedAt: now)
                guard !new.hasExpired(at: Date()),
                    assertion.take(mode: mode, until: new.deadline) else {
                    throw CocoaError(.featureUnsupported)
                }
                session = new
                sessionName = name
                sessionOrigin = origin
                scheduleExpiry(for: new, now: Date())
                if mode == .lidClosed { beginRenewing(sessionID: id) }
            } catch PowerHelperClient.Failure.unknownLeaseStatus {
                // An unrecognized wire result does not authorize rollback.
                stopAfterLeaseFailure(nil, sessionID: id, releaseFailed: releasingPrevious)
            } catch {
                if releasingPrevious {
                    stopAfterLeaseFailure(nil, sessionID: id, releaseFailed: true)
                    return
                }
                // Only an acquisition that reached the helper can have mutated
                // the setting. A failed preparation or a rejected preflight
                // never needs a release selector.
                if helper.hasLidSleepLeaseSession(id) {
                    let confirmed = await cleanUpAcquisition(sessionID: id)
                    guard sessionID == id else { return }
                    clearLocalSession()
                    if !confirmed { return }
                } else {
                    guard sessionID == id else { return }
                    clearLocalSession()
                }
                showStartFailure(error, duration: duration, allowHelperSetup: allowHelperSetup)
            }
        }
    }

    private func restart(_ running: KeepAwakeSession, as mode: KeepAwakeMode) {
        let profile = sessionOrigin == .profile ? sessionName : nil
        start(mode: mode, duration: running.duration, now: running.startedAt,
              name: profile, origin: profile == nil ? .manual : .profile, continuing: running)
    }

    /// Readies the power helper while the running session still holds the
    /// Mac awake. Switching first would drop the session if macOS has yet to
    /// approve the helper.
    private func switchToLidClosed(_ running: KeepAwakeSession) {
        guard let id = sessionID else { return }
        cancelApprovalWait()
        Task {
            do {
                try await helper.prepareForLidSleep()
            } catch {
                guard sessionID == id, mode == .lidClosed else { return }
                showStartFailure(error, duration: running.duration, allowHelperSetup: true, switching: id)
                return
            }
            guard sessionID == id, mode == .lidClosed, let session, session.mode != .lidClosed else { return }
            restart(session, as: .lidClosed)
        }
    }

    /// `switching` names a running session that turns closed-lid once the
    /// helper is allowed, instead of a new one starting.
    private func showStartFailure(_ error: Error, duration: KeepAwakeDuration, allowHelperSetup: Bool,
                                  switching runningID: String? = nil) {
        isStoppedReasonInformational = false
        switch error {
        case StartFailure.protection(let event):
            showSafetyReason(event, id: UUID().uuidString, starting: true)
        case PowerHelperClient.Failure.needsApproval:
            guard allowHelperSetup else {
                errorMessage = String(localized: "Set up the power helper in Battistics before using closed-lid automation.")
                return
            }
            isStoppedReasonInformational = true
            errorMessage = String(localized: "Allow Battistics in System Settings > General > Login Items & Extensions. Closed-lid Keep Awake starts as soon as it is allowed.")
            helper.openLoginItemsSettings()
            waitForHelperApproval(duration: duration, switching: runningID)
        case PowerHelperClient.Failure.installFailed(let domain, let code):
            errorMessage = String(localized: "macOS did not install the power helper that closed-lid mode needs.") + " (\(domain) \(code))"
        case PowerHelperClient.Failure.outdated:
            errorMessage = String(localized: "An older power helper is still running. Restart the Mac to replace it, then try again.")
        case PowerHelperClient.Failure.unsignedBuild:
            errorMessage = PowerHelperClient.unsignedBuildMessage
        case is PowerHelperClient.Failure:
            errorMessage = String(localized: "The power helper did not respond, even after it was registered again. Use Repair in the Power pane or restart the Mac.")
        default:
            errorMessage = String(localized: "macOS did not accept the Keep Awake request. Try again.")
        }
    }

    /// Polls a cheap registration read for a few minutes at most: no
    /// notification reports the approval, and returning to Battistics is not
    /// guaranteed to activate a menu bar app.
    /// With `runningID`, the approval switches that session instead of starting one.
    private func waitForHelperApproval(duration: KeepAwakeDuration, switching runningID: String? = nil) {
        approvalTask?.cancel()
        let unchanged: (KeepAwakeModel) -> Bool = { model in
            guard let runningID else { return model.session == nil }
            return model.sessionID == runningID && model.session != nil
        }
        approvalTask = Task { [weak self] in
            for _ in 0..<180 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                // A different choice since then wins over the old request.
                guard unchanged(self), self.mode == .lidClosed else { break }
                self.helper.refreshStatusIfChanged()
                if self.helper.isInstalled {
                    self.approvalTask = nil
                    if let session = self.session {
                        if session.mode != .lidClosed { self.restart(session, as: .lidClosed) }
                    } else {
                        self.start(mode: .lidClosed, duration: duration)
                    }
                    return
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.approvalTask = nil
            if unchanged(self), self.mode == .lidClosed {
                self.isStoppedReasonInformational = false
                self.errorMessage = String(localized: "Battistics was not allowed in Login Items in time. Allow it there, then turn Keep Awake on again.")
            }
        }
    }

    private func cancelApprovalWait() {
        approvalTask?.cancel()
        approvalTask = nil
    }

    private func saveForRelaunch() {
        guard let session, !isChanging else { return }
        let handover = KeepAwakeHandover(session: session, origin: sessionOrigin.rawValue, name: sessionName,
                                         savedAt: Date(), uptime: ProcessInfo.processInfo.systemUptime)
        UserDefaults.standard.set(try? JSONEncoder().encode(handover), forKey: Prefs.keepAwakeHandover)
    }

    /// Picks up the session an update relaunch interrupted, before anything
    /// publishes this Mac's status, so the iPhone sees it carry on.
    private func resumeAfterUpdate() {
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: Prefs.keepAwakeHandover) else { return }
        defaults.removeObject(forKey: Prefs.keepAwakeHandover)
        guard let handover = try? JSONDecoder().decode(KeepAwakeHandover.self, from: data) else { return }
        let saved = handover.session
        switch handover.outcome(now: Date(), uptime: ProcessInfo.processInfo.systemUptime) {
        case .resume: break
        case .expired:
            lastEnd = .init(reason: .timer, at: saved.deadline ?? handover.savedAt)
            return
        case .slept:
            lastEnd = .init(reason: .slept, at: handover.savedAt)
            return
        case .stale:
            lastEnd = .init(reason: .failure, at: handover.savedAt)
            return
        }
        let origin = RemoteStatus.Origin(rawValue: handover.origin) ?? .manual
        // Their client's connection closed with the old process, and a client never reconnects to a session.
        guard origin != .terminal, origin != .ai else {
            lastEnd = .init(reason: .client, at: handover.savedAt)
            return
        }
        if let event = safety.blockingEvent(unattended: Self.isUnattended(origin: origin, mode: saved.mode)) {
            lastEnd = .init(reason: event == .thermalStop ? .thermal : .battery, at: Date())
            showSafetyReason(event, id: UUID().uuidString)
            return
        }
        guard saved.mode != .lidClosed || helper.isInstalled,
              assertion.take(mode: saved.mode, until: saved.deadline) else {
            lastEnd = .init(reason: .failure, at: Date())
            return
        }
        let id = UUID().uuidString
        sessionID = id
        session = saved
        sessionName = handover.name
        sessionOrigin = origin
        scheduleExpiry(for: saved, now: Date())
        safety.startSession()
        if saved.mode == .lidClosed { reacquireLease(sessionID: id) }
    }

    /// The old process's lease ended with its connection, so the helper
    /// already turned sleep back on; this takes the lid over again at once.
    private func reacquireLease(sessionID id: String) {
        isChanging = true
        Task {
            defer { isChanging = false }
            do {
                let result = try await helper.acquireLidSleepLease(id) { [weak self] in self?.sessionID == id }
                guard sessionID == id else {
                    if result == .success { _ = await cleanUpAcquisition(sessionID: id) }
                    return
                }
                guard result == .success else {
                    stopAfterLeaseFailure(result, sessionID: id)
                    return
                }
                beginRenewing(sessionID: id)
            } catch PowerHelperClient.Failure.unknownLeaseStatus {
                stopAfterLeaseFailure(nil, sessionID: id)
            } catch {
                let confirmed = helper.hasLidSleepLeaseSession(id) ? await cleanUpAcquisition(sessionID: id) : true
                guard sessionID == id else { return }
                if confirmed {
                    stopAfterLeaseFailure(nil, sessionID: id)
                } else {
                    lastEnd = .init(reason: .failure, at: Date())
                    clearLocalSession()
                }
            }
        }
    }

    /// Sleep, shutdown or restart ends a session for good; it does not
    /// pick up again on wake.
    func endForSleep() {
        guard isActive || isChanging else { return }
        let hadSession = session != nil
        stop(reason: .slept)
        guard hadSession else { return }
        isStoppedReasonInformational = true
        errorMessage = String(localized: "Keep Awake ended when the Mac went to sleep.")
    }

    func stop(reason: RemoteStatus.EndReason = .user) {
        if let session {
            // A timer that ran out while the Mac slept ended at its deadline, not at the wake.
            let now = Date()
            lastEnd = .init(reason: reason, at: reason == .timer ? min(session.deadline ?? now, now) : now)
        }
        let leaseID = session?.mode == .lidClosed ? sessionID : nil
        if approvalTask != nil {
            cancelApprovalWait()
            errorMessage = nil
        }
        clearLocalSession()
        // A pending start owns its cleanup and keeps changes serialized until
        // its reply arrives. Invalidating sessionID prevents it from starting.
        guard !isChanging, let leaseID else { return }
        isChanging = true
        Task {
            defer { isChanging = false }
            do {
                let result = try await helper.releaseLidSleepLease(leaseID)
                if result != .success && result != .inactive {
                    showStoppedReason(result, sessionID: leaseID, releaseFailed: true)
                }
            } catch {
                showStoppedReason(nil, sessionID: leaseID, releaseFailed: true)
            }
        }
    }

    private func cleanUpAcquisition(sessionID id: String) async -> Bool {
        do {
            let result = try await helper.releaseLidSleepLease(id)
            if result == .success || result == .inactive { return true }
            showStoppedReason(result, sessionID: id, releaseFailed: true)
        } catch {
            showStoppedReason(nil, sessionID: id, releaseFailed: true)
        }
        return false
    }

    private func clearLocalSession(keepingAssertion: Bool = false) {
        let endedID = sessionID
        safety.endSession()
        sessionID = nil
        expiryTask?.cancel()
        expiryTask = nil
        leaseTask?.cancel()
        leaseTask = nil
        if let renewalActivity {
            ProcessInfo.processInfo.endActivity(renewalActivity)
            self.renewalActivity = nil
        }
        if !keepingAssertion { assertion.release() }
        session = nil
        sessionName = nil
        sessionOrigin = .manual
        if let endedID { onOwnershipReleased?(endedID) }
    }

    func toggle() {
        if isActive { stop() } else { start(mode: mode, duration: duration) }
    }

    func sleepDisplayNow() {
        let requestedSessionID = sessionID
        Task {
            let success: Bool
            do {
                try await DisplaySleep.now()
                success = true
            } catch { success = false }
            // A late display command must not replace the retained reason for
            // a session that stopped while the command was running.
            guard sessionID == requestedSessionID else { return }
            if !success {
                isStoppedReasonInformational = false
                errorMessage = String(localized: "macOS could not put the display to sleep.")
            }
        }
    }

    private func beginRenewing(sessionID id: String) {
        renewalActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Renewing the closed-lid Keep Awake lease")
        renewLease(sessionID: id)
    }

    private func renewLease(sessionID id: String) {
        leaseTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, let self, self.sessionID == id else { return }
                await self.reconcileLease(sessionID: id)
            }
        }
    }

    private func reconcileAfterWakeOrActivation() {
        safety.refresh()
        guard let session else { return }
        if session.hasExpired(at: Date()) {
            stop(reason: .timer)
        } else if session.mode == .lidClosed, !isChanging, let id = sessionID {
            // While changing, the lease is still being taken over after an update.
            Task { await reconcileLease(sessionID: id) }
        }
    }

    private func reconcileLease(sessionID id: String) async {
        guard sessionID == id, session?.mode == .lidClosed,
            reconcilingSessionID != id else { return }
        reconcilingSessionID = id
        defer { if reconcilingSessionID == id { reconcilingSessionID = nil } }
        do {
            let result = try await helper.renewLidSleepLease(id)
            guard sessionID == id else { return }
            if result != .success { stopAfterLeaseFailure(result, sessionID: id) }
        } catch {
            guard sessionID == id else { return }
            // Unknown results and transport failures cannot prove an external
            // change. Stop renewing and let the helper resolve its own lease.
            stopAfterLeaseFailure(nil, sessionID: id)
        }
    }

    /// Ends the session if it is still the current one; a superseded start
    /// only reports why it failed.
    private func stopAfterLeaseFailure(
        _ result: LidSleepLeaseResult?, sessionID id: String, releaseFailed: Bool = false
    ) {
        if sessionID == id {
            if session != nil { lastEnd = .init(reason: .failure, at: Date()) }
            clearLocalSession()
        }
        // Ownership was lost: no release/rollback RPC and no automatic restart.
        showStoppedReason(result, sessionID: id, releaseFailed: releaseFailed)
    }

    private func showStoppedReason(
        _ result: LidSleepLeaseResult?, sessionID id: String, releaseFailed: Bool = false
    ) {
        let message: String
        if result == .ownershipLost {
            message = String(localized: "The system sleep setting changed elsewhere. Your current setting was kept.")
        } else if releaseFailed || result == .failed || result == .unavailable || result == nil {
            message = String(localized: "Keep Awake stopped, but the system sleep setting could not be confirmed. Check your system sleep settings.")
        } else if result == .inactive {
            message = String(localized: "The closed-lid Keep Awake session ended.")
        } else {
            message = String(localized: "The power helper could not confirm the closed-lid session. Keep Awake has stopped.")
        }
        isStoppedReasonInformational = result == .ownershipLost || result == .inactive
        errorMessage = message
        notice.show(sessionID: id, message: message)
    }

    /// Seconds left, or nil when the session has no deadline or none is
    /// running. Read from the deadline, never from a counter, so it stays
    /// correct through app nap and sleep.
    func remaining(at now: Date = Date()) -> TimeInterval? {
        session?.remaining(at: now)
    }

    private func showSafetyReason(_ event: KeepAwakeSafetyPolicy.Event, id: String, starting: Bool = false) {
        isStoppedReasonInformational = true
        errorMessage = KeepAwakeSafetyMonitor.message(for: event, starting: starting)
        notice.show(sessionID: id, message: errorMessage ?? "",
                    title: starting ? String(localized: "Keep Awake not started") : String(localized: "Keep Awake stopped"))
    }

    /// Adds time to a timed session. A phone or this Mac extending a task
    /// started by a command or an AI client takes it over, so the task
    /// ending no longer ends the session.
    @discardableResult
    func extend(byMinutes minutes: Int, origin: RemoteStatus.Origin = .manual, name: String? = nil) -> Bool {
        guard !isChanging, let current = session,
              let new = current.extended(byMinutes: minutes, now: Date()) else { return false }
        guard assertion.take(mode: new.mode, until: new.deadline) else {
            refuseAssertion()
            return false
        }
        session = new
        scheduleExpiry(for: new, now: Date())
        if sessionOrigin == .terminal || sessionOrigin == .ai {
            sessionOrigin = origin
            sessionName = name
            if let sessionID { onOwnershipReleased?(sessionID) }
        }
        return true
    }

    /// macOS would not hold the new assertion, so the session cannot go on.
    private func refuseAssertion() {
        stop(reason: .failure)
        isStoppedReasonInformational = false
        errorMessage = String(localized: "macOS did not accept the Keep Awake request. Try again.")
    }

    /// A new duration counts from now. The closed-lid lease is untouched; it
    /// does not carry a deadline of its own.
    private func retime(_ current: KeepAwakeSession, to duration: KeepAwakeDuration) {
        guard !isChanging else { return }
        let now = Date()
        let new = KeepAwakeSession(mode: current.mode, duration: duration, startedAt: now)
        guard assertion.take(mode: new.mode, until: new.deadline, now: now) else {
            refuseAssertion()
            return
        }
        session = new
        scheduleExpiry(for: new, now: now)
        // A duration picked on this Mac takes the session over from automation or a phone.
        if sessionOrigin != .profile {
            sessionOrigin = .manual
            sessionName = nil
        }
        if let sessionID { onOwnershipReleased?(sessionID) }
    }

    /// One-shot, not a poll. The kernel releases the assertion on its own
    /// timeout regardless; this exists so the UI clears at the same moment.
    private func scheduleExpiry(for session: KeepAwakeSession, now: Date) {
        expiryTask?.cancel()
        guard let deadline = session.deadline else {
            expiryTask = nil
            return
        }
        let interval = max(deadline.timeIntervalSince(now), 0)
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(interval))
            guard !Task.isCancelled else { return }
            self?.stop(reason: .timer)
        }
    }
}

// Display names live in the app target: `String(localized:)` inside the
// package would resolve against the package bundle, not the app's, so the
// Turkish strings would never be found.
extension KeepAwakeMode {
    var label: String {
        switch self {
        case .displayOn: String(localized: "Keep the display on")
        case .displayMaySleep: String(localized: "Let the display sleep")
        case .lidClosed: String(localized: "Stay awake with the lid closed")
        }
    }

    var caption: String? {
        switch self {
        case .displayOn: nil
        case .displayMaySleep: String(localized: "The display follows its sleep timer while the Mac keeps running.")
        case .lidClosed: String(localized: "Uses the power helper, set up the first time you turn this on. Keeps the Mac running with its lid closed on battery or adapter.")
        }
    }
}

extension KeepAwakeDuration {
    var label: String {
        switch self {
        case .fifteenMinutes: String(localized: "15 minutes")
        case .thirtyMinutes: String(localized: "30 minutes")
        case .oneHour: String(localized: "1 hour")
        case .twoHours: String(localized: "2 hours")
        case .fourHours: String(localized: "4 hours")
        case .sixHours: String(localized: "6 hours")
        case .twelveHours: String(localized: "12 hours")
        case .indefinite: String(localized: "Until I turn it off")
        }
    }
}
