import AppKit
import BattisticsCore
import BattisticsRemote
import CloudKit
import Foundation
import IOKit
import Observation
import SystemConfiguration

/// Shares this Mac with the user's iPhones through their private iCloud
/// database: a status record and alerts out, commands in. Off by default.
@MainActor
@Observable
final class RemoteAccessModel {
    var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Prefs.remoteEnabled)
            updateNapActivity()
            if enabled {
                NSApplication.shared.registerForRemoteNotifications()
                startNearby()
                Task { await sync() }
            } else {
                UserDefaults.standard.set(true, forKey: Prefs.remoteWithdrawPending)
                stopNearby(revoke: true)
                Task {
                    await withdraw()
                    startTicker()
                }
            }
            if enabled { startTicker() }
        }
    }
    var closedLidAllowed: Bool {
        didSet {
            UserDefaults.standard.set(closedLidAllowed, forKey: Prefs.remoteClosedLidAllowed)
            if closedLidAllowed, cloud != nil {
                Task { try? await helper.prepareForLidSleep() }
            }
            publishSoon()
        }
    }
    /// Why sharing is not working right now, in the user's language.
    private(set) var problem: String?
    private(set) var lastPublished: Date?
    private(set) var bluetoothState = NearbyBluetoothState.current()
    private(set) var localNetworkState = NearbyLocalNetworkState.inactive
    private(set) var connectedPhones: [RemotePhoneInfo] = []

    @ObservationIgnored private let awake: KeepAwakeModel
    @ObservationIgnored private let automation: AutomationModel
    @ObservationIgnored private let helper: PowerHelperClient
    @ObservationIgnored let network: NetworkMonitor
    /// Updated after a phone changes a setting, so the Mac's own panes show it too.
    @ObservationIgnored private let powerSettings: PowerSettingsModel?
    @ObservationIgnored private let cloud: RemoteCloud?
    @ObservationIgnored private let chargeHistory: @Sendable () async -> [RemoteStatus.ChargePoint]
    /// The app's latest reading, so polls do not each read the battery again.
    @ObservationIgnored private let battery: @MainActor () -> BatterySnapshot?
    /// The last published status before history and power settings were added, for cheap comparisons.
    @ObservationIgnored private var lastCheap: RemoteStatus?
    /// The last full status published, which alerts compare against.
    @ObservationIgnored private var lastStatus: RemoteStatus?
    @ObservationIgnored private var lastCommand: RemoteStatus.CommandResult?
    @ObservationIgnored private var lastCommandAt: Date?
    /// A phone asked the Mac to sleep; it does once the answer is out.
    @ObservationIgnored private var pendingSleep: RemotePendingSleep?
    /// Published as the Mac's last word before sleeping.
    @ObservationIgnored private var sleptAt: Date?
    @ObservationIgnored private var sleepWatcher: SleepWatcher?
    @ObservationIgnored private var extras: RemoteStatus.Extras?
    @ObservationIgnored private var alertOutbox = UserDefaults.standard.data(forKey: Prefs.remoteAlertOutbox)
        .flatMap { try? RemoteWire.decode(RemoteAlertOutbox.self, from: $0) } ?? RemoteAlertOutbox()
    @ObservationIgnored private var publishing: Task<Void, Error>?
    @ObservationIgnored private var retryAt: Date?
    @ObservationIgnored private var cachedPower: (settings: PowerSettings?, at: Date)?
    @ObservationIgnored private var syncing = false
    @ObservationIgnored private var pendingPublish: Task<Void, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var napActivity: NSObjectProtocol?
    @ObservationIgnored private var pushObserver: NSObjectProtocol?
    @ObservationIgnored private var powerStateObserver: NSObjectProtocol?
    @ObservationIgnored private var accountObserver: NSObjectProtocol?
    @ObservationIgnored private let nearby = NearbyHost()
    @ObservationIgnored private var nearbyCredential: NearbyCredential?
    @ObservationIgnored private var accountID: String?
    @ObservationIgnored private var nearbySetup: Task<Void, Never>?
    @ObservationIgnored private var nearbyRegistered = false
    @ObservationIgnored private var nearbyGeneration = 0
    @ObservationIgnored private var nearbyRetryAt = Date.distantPast
    @ObservationIgnored private var activeCommandID: String?
    @ObservationIgnored private var commandWork: [String: (request: RemoteRequest, generation: Int, work: Task<RemoteStatus, Error>)] = [:]
    @ObservationIgnored private let commandJournal: RemoteCommandJournal
    @ObservationIgnored private let withdrawal = RemoteWithdrawal()
    @ObservationIgnored let macID: String

    init(awake: KeepAwakeModel, automation: AutomationModel, helper: PowerHelperClient,
         network: NetworkMonitor, powerSettings: PowerSettingsModel? = nil,
         cloud: RemoteCloud? = RemoteCloud.isEntitled ? RemoteCloud() : nil,
         commandJournal: RemoteCommandJournal? = nil,
         battery: @escaping @MainActor () -> BatterySnapshot? = { BatteryReader.read() },
         chargeHistory: @escaping @Sendable () async -> [RemoteStatus.ChargePoint] = { [] }) {
        self.awake = awake
        self.automation = automation
        self.helper = helper
        self.network = network
        self.powerSettings = powerSettings
        self.cloud = cloud
        self.chargeHistory = chargeHistory
        self.battery = battery
        let id = Self.savedMacID()
        macID = id
        self.commandJournal = commandJournal ?? RemoteCommandJournal(url:
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Battistics/Remote/\(id).json"))
        enabled = UserDefaults.standard.bool(forKey: Prefs.remoteEnabled)
        closedLidAllowed = UserDefaults.standard.bool(forKey: Prefs.remoteClosedLidAllowed)
        nearby.onBluetoothState = { [weak self] in self?.bluetoothState = $0 }
        nearby.onLocalNetworkState = { [weak self] in self?.localNetworkState = $0 }
        network.onChange = { [weak self] in self?.publishSoon() }
        pushObserver = NotificationCenter.default.addObserver(
            forName: .battisticsRemotePush, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { await self?.sync() } }
        }
        powerStateObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cachedPower = nil
                self?.publishSoon()
            }
        }
        observeSession()
        observePowerSettings()
        sleepWatcher = SleepWatcher(willSleep: { [weak self] in await self?.goingToSleep() },
                                    didWake: { [weak self] in self?.woke() })
        startTicker()
        updateNapActivity()
        accountObserver = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.stopNearby(revoke: true)
                self.accountID = nil
                await self.cloud?.accountDidChange()
                self.startNearby()
                self.publishSoon(force: true)
            }
        }
        if enabled, cloud != nil {
            NSApplication.shared.registerForRemoteNotifications()
            startNearby()
            Task { await sync() }
        }
    }

    /// Alert records this Mac posted, kept across relaunches until deleted.
    private var postedEvents: [String: Date] {
        get { UserDefaults.standard.dictionary(forKey: Prefs.remotePostedEvents) as? [String: Date] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Prefs.remotePostedEvents) }
    }

    /// False for builds not signed for iCloud, such as local ad-hoc builds.
    var isAvailable: Bool { cloud != nil }

    func refreshNearbyAccess() { nearby.refreshAccess() }

    // MARK: iCloud

    /// Runs commands addressed to this Mac, then publishes the result. The
    /// heartbeat goes out even when reading commands fails, so a fetch error
    /// never makes a running Mac look offline on the phone.
    func sync() async {
        let generation = nearbyGeneration
        await withdrawal.settle()
        guard enabled, let cloud, !syncing else { return }
        guard generation == nearbyGeneration else { return }
        if let retryAt, retryAt > .now { return }
        syncing = true
        defer { syncing = false }
        var failure: Error?
        var handled = false
        var recordMissing = false
        do {
            try await ensureAccount()
            let inbox = try await cloud.inbox(macID: macID)
            guard enabled, generation == nearbyGeneration else { return }
            connectedPhones = inbox.phones
            // After a relaunch, alerts compare against what the phones last saw.
            if lastStatus == nil { lastStatus = inbox.status }
            recordMissing = inbox.status == nil
            if recordMissing { nearbyRegistered = false; startNearby() }
            // The slot keeps its last command. One answered before a relaunch
            // is named in this Mac's own record, so it never runs twice.
            // A changed lastCommand also makes the normal publication below
            // noticeable, so a failed nearby ACK publish is retried promptly.
            let answered = lastCommand?.id ?? inbox.status?.lastCommand?.id
            if let request = inbox.command, request.id != answered,
               -request.sentAt.timeIntervalSinceNow < RemoteRequest.lifetime {
                let answer = try await executeCommand(request)
                guard enabled, generation == nearbyGeneration else { return }
                lastCommand = answer.lastCommand
                try await publish(force: true, quick: request.operation != .setLowPower)
                handled = true
                // The phone has its answer, unless another one was saved in its
                // place. A slow request below could outlast the time a sleep
                // stays valid.
                if lastStatus?.lastCommand?.id == request.id, await sleepIfRequested(by: request.id) {
                    problem = nil
                    return
                }
            }
            // Alerts only need to live long enough to be pushed.
            let expired = postedEvents.filter { -$0.value.timeIntervalSinceNow > 10 * 60 }.keys
            if !expired.isEmpty {
                try await cloud.delete(Array(expired))
                guard enabled, generation == nearbyGeneration else { return }
                postedEvents = postedEvents.filter { !expired.contains($0.key) }
            }
        } catch {
            failure = error
        }
        guard enabled, generation == nearbyGeneration else { return }
        // A lost or recreated zone has no status record, however unchanged this Mac is.
        let zoneGone = [.zoneNotFound, .userDeletedZone].contains((failure as? CKError)?.code)
        if (failure as? CKError)?.retryAfterSeconds == nil {
            do {
                try await publish(force: handled || zoneGone || recordMissing)
            } catch {
                failure = error
            }
        }
        if let seconds = (failure as? CKError)?.retryAfterSeconds {
            retryAt = .now.addingTimeInterval(seconds)
        }
        problem = failure.map(Self.describe)
        if let answered = lastStatus?.lastCommand?.id { await sleepIfRequested(by: answered) }
    }

    @discardableResult
    private func sleepIfRequested(by commandID: String) async -> Bool {
        guard let pendingSleep, pendingSleep.commandID == commandID else { return false }
        self.pendingSleep = nil
        // Keep Awake ended for this request, so a session now is a newer choice.
        guard pendingSleep.isCurrent(), !awake.isActive, !awake.isChanging else { return false }
        try? await SystemSleep.now()
        return true
    }

    private func startNearby() {
        guard enabled, let cloud, nearbySetup == nil, !nearbyRegistered, Date.now >= nearbyRetryAt else { return }
        let generation = nearbyGeneration
        nearbySetup = Task { [weak self] in
            guard let self else { return }
            defer { self.nearbySetup = nil }
            do {
                try Task.checkCancellation()
                guard self.enabled, generation == self.nearbyGeneration else { return }
                await self.withdrawal.settle()
                try Task.checkCancellation()
                guard self.enabled, generation == self.nearbyGeneration else { return }
                try await self.ensureAccount()
                try Task.checkCancellation()
                guard self.enabled, generation == self.nearbyGeneration, let accountID = self.accountID else { return }
                let rotate = UserDefaults.standard.bool(forKey: "remoteNearbyRekeyRequired")
                let saved = rotate ? nil : try NearbyKeychain.load(.mac, macID: self.macID, accountID: accountID)
                let credential = try saved ?? NearbyCredential.generate(macID: self.macID)
                try NearbyKeychain.save(credential, owner: .mac, accountID: accountID)
                UserDefaults.standard.set(false, forKey: "remoteNearbyRekeyRequired")
                self.nearbyCredential = credential
                self.nearby.start(credential, read: { [weak self] in
                    guard let self, self.enabled else { throw NearbyError.unavailable }
                    return try await self.stamped(self.reusingEnrichment(self.status()))
                }, command: { [weak self] request in
                    guard let self else { throw NearbyError.unavailable }
                    return try await self.executeCommand(request)
                }, delivered: { [weak self] id in
                    await self?.sleepIfRequested(by: id)
                })
                let name = RemoteCloud.nearbyCredentialRecordName(for: self.macID, discoveryID: credential.discoveryID)
                var names = Set(UserDefaults.standard.stringArray(forKey: "remoteNearbyRecords") ?? [])
                names.insert(name)
                UserDefaults.standard.set(Array(names), forKey: "remoteNearbyRecords")
                try await self.withdrawal.publish { try await cloud.publishNearbyCredential(credential) }
                guard self.enabled, generation == self.nearbyGeneration else { return }
                self.nearbyRegistered = true
                self.publishSoon(force: true)
            } catch {
                if generation == self.nearbyGeneration { self.nearbyRetryAt = .now.addingTimeInterval(60) }
            }
        }
    }

    private func stopNearby(revoke: Bool) {
        nearbyGeneration += 1
        connectedPhones = []
        retryAt = nil
        problem = nil
        pendingPublish?.cancel()
        for item in commandWork.values { item.work.cancel() }
        commandWork = [:]
        activeCommandID = nil
        pendingSleep = nil
        nearbySetup?.cancel()
        nearby.stop()
        nearbyRegistered = false
        nearbyRetryAt = .distantPast
        nearbyCredential = nil
        if revoke {
            // Even a locked/unavailable Keychain must not make the next enable
            // silently reuse a credential whose trust has been revoked.
            UserDefaults.standard.set(true, forKey: "remoteNearbyRekeyRequired")
            try? NearbyKeychain.remove(.mac, macID: macID)
        }
    }

    private func ensureAccount() async throws {
        guard accountID == nil, let cloud else { return }
        let generation = nearbyGeneration
        let verified = try await cloud.accountIdentity()
        guard generation == nearbyGeneration, !Task.isCancelled else { throw NearbyError.unavailable }
        if UserDefaults.standard.string(forKey: "remoteAccountBinding") != verified {
            lastCheap = nil
            lastStatus = nil
            lastPublished = nil
            lastCommand = nil
            lastCommandAt = nil
            extras = nil
            connectedPhones = []
            postedEvents = [:]
            alertOutbox = RemoteAlertOutbox()
            saveAlertOutbox()
            UserDefaults.standard.removeObject(forKey: "remoteNearbyRecords")
            UserDefaults.standard.set(verified, forKey: "remoteAccountBinding")
        }
        accountID = verified
    }

    private func commandIsCurrent(_ generation: Int) -> Bool {
        enabled && generation == nearbyGeneration && !Task.isCancelled
    }

    private func stamped(_ status: RemoteStatus) async throws -> RemoteStatus {
        var status = status
        status.revision = try await commandJournal.nextRevision()
        return status
    }

    func executeCommand(_ request: RemoteRequest) async throws -> RemoteStatus {
        let generation = nearbyGeneration
        try await ensureAccount()
        guard commandIsCurrent(generation) else { throw NearbyError.unavailable }
        let accountID = accountID
        if let existing = commandWork[request.id] {
            guard existing.request.isSameCommand(as: request) else { throw NearbyError.commandCollision }
            return try await existing.work.value
        }
        let mayExecute = activeCommandID == nil && pendingSleep?.isCurrent() != true
        if mayExecute { activeCommandID = request.id }
        let work = Task<RemoteStatus, Error> { [weak self] in
            guard let self else { throw NearbyError.unavailable }
            guard self.commandIsCurrent(generation) else { throw NearbyError.unavailable }
            let result: RemoteStatus.CommandResult
            let admission = try await self.commandJournal.claim(request, accountID: accountID)
            guard self.commandIsCurrent(generation) else {
                if case .execute = admission {
                    try? await self.commandJournal.complete(.init(id: request.id, failure: .init(.unavailable)), accountID: accountID)
                }
                throw NearbyError.unavailable
            }
            switch admission {
            case .completed(let previous): result = previous
            case .uncertain:
                result = .init(id: request.id, failure: .init(.startFailed,
                    String(localized: "This change may already have been applied. Check the Mac before trying again.")))
                guard self.commandIsCurrent(generation) else { throw NearbyError.unavailable }
                try await self.commandJournal.complete(result, accountID: accountID)
            case .execute:
                guard self.commandIsCurrent(generation) else { throw NearbyError.unavailable }
                result = .init(id: request.id, failure: mayExecute ? await self.handle(request, generation: generation) : .init(.busy))
                guard self.commandIsCurrent(generation) else { throw NearbyError.unavailable }
                do {
                    try await self.commandJournal.complete(result, accountID: accountID)
                } catch {
                    // The phone will hear that the outcome is unknown.
                    if self.pendingSleep?.commandID == request.id { self.pendingSleep = nil }
                    throw error
                }
            }
            guard self.commandIsCurrent(generation) else { throw NearbyError.unavailable }
            self.lastCommand = result
            self.lastCommandAt = .now
            // Order the sample before asynchronous enrichment. A slow settings
            // read must not outrank a newer nearby sample collected meanwhile.
            var status = try await self.stamped(self.status())
            status = request.operation == .setLowPower ? await self.enriched(status) : self.reusingEnrichment(status)
            status.lastCommand = result
            guard self.commandIsCurrent(generation) else { throw NearbyError.unavailable }
            self.publishSoon(force: true)
            return status
        }
        commandWork[request.id] = (request, generation, work)
        defer {
            if commandWork[request.id]?.generation == generation { commandWork[request.id] = nil }
            if generation == nearbyGeneration, activeCommandID == request.id { activeCommandID = nil }
        }
        return try await work.value
    }

    /// The system is already committed to sleep, shutdown or restart. Keep Awake
    /// ends here, whether or not phones are told, and a sharing Mac says so
    /// in the last status the phone will see until wake.
    private func goingToSleep() async {
        pendingSleep = nil
        awake.endForSleep()
        // macOS waits 8 seconds at most, and the save and push still follow.
        let deadline = Date.now.addingTimeInterval(2)
        while awake.isChanging, Date.now < deadline { try? await Task.sleep(for: .milliseconds(100)) }
        guard enabled, cloud != nil else { return }
        sleptAt = .now
        try? await publish(force: true, quick: true)
    }

    private func woke() {
        pendingSleep = nil
        guard sleptAt != nil else { return }
        sleptAt = nil
        publishSoon(force: true)
    }

    /// Ends Keep Awake and waits for a closed-lid session to give back
    /// macOS's sleep setting, so the answer says whether the Mac can sleep.
    private func prepareToSleep(_ request: RemoteRequest, generation: Int) async -> RemoteFailure? {
        guard commandIsCurrent(generation) else { return .init(.unavailable) }
        let sleep = RemotePendingSleep(commandID: request.id, sentAt: request.sentAt)
        let tooLate = RemoteFailure(.startFailed, String(localized: "The request reached the Mac too late. Try again."))
        // Keep Awake must not end for a sleep that will not follow.
        guard sleep.isCurrent() else { return tooLate }
        if awake.isActive || awake.isChanging { awake.stop(reason: .phone) }
        let deadline = Date.now.addingTimeInterval(10)
        while awake.isChanging, Date.now < deadline, commandIsCurrent(generation) {
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard commandIsCurrent(generation) else { return .init(.unavailable) }
        let sleepDisabled = (try? await SystemSleep.isDisabled()) == true
        guard commandIsCurrent(generation) else { return .init(.unavailable) }
        if awake.isChanging || sleepDisabled {
            return .init(.startFailed, String(localized: "Sleep is turned off on this Mac. Choose Allow Sleep in Battistics › Power."))
        }
        guard sleep.isCurrent() else { return tooLate }
        pendingSleep = sleep
        return nil
    }

    /// One at a time, so an older reading never lands after a newer one.
    /// `quick` reuses the last published history and power settings instead
    /// of reading them again.
    private func publish(force: Bool, quick: Bool = false) async throws {
        let previous = publishing
        let next = Task { [weak self] in
            _ = await previous?.result
            try await self?.publishNow(force: force, quick: quick)
        }
        publishing = next
        try await next.value
    }

    /// Compares the cheap part of the status first, so a poll that changes
    /// nothing costs no history query and no `pmset` spawn.
    private func publishNow(force: Bool, quick: Bool = false) async throws {
        guard enabled, let cloud else { return }
        let generation = nearbyGeneration
        await withdrawal.settle()
        guard enabled, generation == nearbyGeneration else { return }
        try await ensureAccount()
        guard enabled, generation == nearbyGeneration else { return }
        var status = status()
        status.lastCommand = lastCommand
        if !force, let lastCheap, let lastPublished, -lastPublished.timeIntervalSinceNow < status.heartbeatSeconds,
           !status.differsNoticeably(from: lastCheap) {
            return
        }
        let cheap = status
        status = try await stamped(status)
        status = quick ? reusingEnrichment(status) : await enriched(status)
        guard enabled, generation == nearbyGeneration else { return }
        let publishedStatus = status
        let macID = macID
        try await withdrawal.publish { try await cloud.publish(publishedStatus, macID: macID) }
        // Withdrawal joins the SDK write before deleting its records. A late
        // publisher must never delete a replacement sharing session's status.
        guard enabled, generation == nearbyGeneration else { return }
        lastCheap = cheap
        RemoteTrace.record(.cloudPublished, macID: macID, status: status)
        lastPublished = Date()
        alertOutbox.record(from: lastStatus, to: status)
        saveAlertOutbox()
        lastStatus = status
        // The Mac is about to sleep for a phone, and uploads could outlast
        // the time that stays valid. Going to sleep publishes them.
        if let pendingSleep, pendingSleep.commandID == status.lastCommand?.id, pendingSleep.isCurrent() { return }
        for item in alertOutbox.pending {
            guard enabled, generation == nearbyGeneration else { break }
            guard let text = item.alert.pushText else { continue }
            postedEvents[item.id] = .now
            do {
                try await withdrawal.publish {
                    try await cloud.post(item.id, title: text.title, body: text.body,
                                         collapseID: "\(macID).\(item.alert.kind.rawValue)")
                }
                guard enabled, generation == nearbyGeneration else { break }
                alertOutbox.acknowledge(item.id)
                saveAlertOutbox()
            } catch {
                // The persisted event keeps its id for the next publish.
            }
        }
    }

    private func saveAlertOutbox() {
        UserDefaults.standard.set(try? RemoteWire.encode(alertOutbox), forKey: Prefs.remoteAlertOutbox)
    }

    /// Coalesces bursts of changes into one write.
    private func publishSoon(force: Bool = false) {
        guard enabled, cloud != nil else { return }
        let generation = nearbyGeneration
        pendingPublish?.cancel()
        pendingPublish = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            do {
                try await self.publish(force: force)
                guard self.enabled, generation == self.nearbyGeneration else { return }
                self.problem = nil
                // The answer to a nearby request can be lost and reach the phone this way.
                if let answered = self.lastStatus?.lastCommand?.id { await self.sleepIfRequested(by: answered) }
            } catch {
                guard self.enabled, generation == self.nearbyGeneration else { return }
                self.problem = Self.describe(error)
            }
        }
    }

    /// Removes this Mac from the user's phones.
    private func withdraw() async {
        await withdrawal.run { [weak self] in await self?.withdrawNow() }
    }

    private func withdrawNow() async {
        guard !enabled else { return }
        let generation = nearbyGeneration
        pendingPublish?.cancel()
        lastCheap = nil
        lastStatus = nil
        lastPublished = nil
        alertOutbox = RemoteAlertOutbox()
        saveAlertOutbox()
        problem = nil
        // Retried by the ticker until it lands, or phones keep a ghost of this Mac.
        guard !enabled, let cloud else { return }
        do { try await ensureAccount() } catch { return }
        guard !enabled, generation == nearbyGeneration else { return }
        let removed: Bool
        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            try await cloud.cancelCommand(nil, macID: macID, until: deadline)
            guard !enabled, generation == nearbyGeneration else { return }
            let nearbyRecords = UserDefaults.standard.stringArray(forKey: "remoteNearbyRecords") ?? []
            // Keep the mailbox as a conditional tombstone. An unconditional
            // slot delete could erase a newer phone command racing withdrawal.
            try await cloud.delete([macID, RemoteCloud.phoneRegistryRecordName(for: macID)] + postedEvents.keys + nearbyRecords, until: deadline)
            guard !enabled, generation == nearbyGeneration else { return }
            UserDefaults.standard.removeObject(forKey: "remoteNearbyRecords")
            postedEvents = [:]
            removed = true
        } catch let error as CKError where [.zoneNotFound, .userDeletedZone].contains(error.code) {
            removed = true
        } catch {
            removed = false
        }
        UserDefaults.standard.set(!removed && !enabled, forKey: Prefs.remoteWithdrawPending)
    }

    /// Low Power policy changes made in the Mac's own panes post no system notification.
    private func observePowerSettings() {
        guard let powerSettings else { return }
        withObservationTracking {
            _ = powerSettings.settings
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.cachedPower = nil
                self?.publishSoon(force: true)
                self?.observePowerSettings()
            }
        }
    }

    private func observeSession() {
        withObservationTracking {
            _ = awake.session
            _ = awake.lastEnd
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.publishSoon()
                self?.observeSession()
            }
        }
    }

    /// Polls for phone commands because macOS throttles silent pushes: every
    /// few seconds right after a command, otherwise slower. Each poll is a delta fetch, so an idle zone costs one small
    /// request. Stops while sharing is off and nothing is left to withdraw.
    private func startTicker() {
        guard ticker == nil, cloud != nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                let interval = self?.pollInterval ?? 15
                try? await Task.sleep(for: .seconds(interval))
                guard let self, !Task.isCancelled else { return }
                self.startNearby()
                if !self.enabled {
                    guard UserDefaults.standard.bool(forKey: Prefs.remoteWithdrawPending) else {
                        self.ticker = nil
                        return
                    }
                    await self.withdraw()
                }
                await self.sync()
            }
        }
    }

    /// App Nap stretches a windowless app's timers far past the phone's
    /// wait, so the Mac sits out commands while sharing is on. Idle sleep is
    /// still allowed.
    private func updateNapActivity() {
        if enabled, cloud != nil, napActivity == nil {
            napActivity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Answering Battistics Remote")
        } else if !enabled, let activity = napActivity {
            ProcessInfo.processInfo.endActivity(activity)
            napActivity = nil
        }
    }

    /// Not faster during a session: one polled every few seconds for hours
    /// keeps the radios busy, over cellular on Hotspot.
    private var pollInterval: TimeInterval {
        let recentCommand = lastCommandAt.map { -$0.timeIntervalSinceNow < 120 } ?? false
        return recentCommand ? 4 : 15
    }

    private static func describe(_ error: Error) -> String {
        switch (error as? CKError)?.code {
        case .notAuthenticated:
            String(localized: "Sign in to iCloud on this Mac to share it with your iPhone.")
        case .networkUnavailable, .networkFailure:
            String(localized: "This Mac is offline. Sharing resumes when it reconnects.")
        case .quotaExceeded:
            String(localized: "iCloud storage is full.")
        default:
            String(localized: "iCloud did not accept the update. Battistics will try again.")
        }
    }

    // MARK: Commands

    /// nil when the command was carried out.
    func handle(_ request: RemoteRequest, generation: Int? = nil) async -> RemoteFailure? {
        let generation = generation ?? nearbyGeneration
        guard commandIsCurrent(generation) else { return .init(.unavailable) }
        switch request.operation {
        case .stop:
            if awake.isActive || awake.isChanging { awake.stop(reason: .phone) }
            return nil
        case .start:
            return await start(request, generation: generation)
        case .setLowPower:
            return await setLowPower(request, generation: generation)
        case .sleepDisplay:
            return await sleepDisplay(generation: generation)
        case .inspect:
            let sample = await Self.inspect()
            guard commandIsCurrent(generation) else { return .init(.unavailable) }
            extras = sample
            return nil
        case .extend:
            return extend(request)
        case .sleep:
            return await prepareToSleep(request, generation: generation)
        case .unknown:
            return .init(.invalidRequest)
        }
    }

    /// Accessory batteries and the busiest apps, measured only when a phone asks.
    private static func inspect() async -> RemoteStatus.Extras {
        async let hid = PeripheralBatteryReader.read()
        async let bluetooth = BluetoothBatteryReader.fetch()
        async let samples = ProcessEnergySampler.sample(over: .seconds(3), limit: 5)
        var accessories: [String: PeripheralBattery] = [:]
        for battery in await hid + bluetooth { accessories[battery.id] = battery }
        return .init(
            sampledAt: .now,
            accessories: accessories.values
                .sorted(by: PeripheralBattery.displayOrder)
                .map { .init(name: $0.name == PeripheralBattery.unknownName ? String(localized: "Accessory") : $0.name,
                             percent: $0.percent, detail: $0.detail) },
            apps: await samples.map { .init(name: $0.name, cpuPercent: ($0.cpuPercent * 10).rounded() / 10,
                                            energyShare: $0.energyShare) })
    }

    private func setLowPower(_ request: RemoteRequest, generation: Int) async -> RemoteFailure? {
        guard let policy = request.lowPowerPolicy else {
            return .init(.invalidRequest)
        }
        let setting = policy.setting
        do {
            try await helper.requireCurrent()
            guard commandIsCurrent(generation) else { return .init(.unavailable) }
            try await helper.apply(.lowPowerMode(setting))
        } catch {
            return .init(.helperUnavailable)
        }
        let verified = if let powerSettings { await powerSettings.refresh() } else { await PowerSettingsReader.fetch() }
        cachedPower = (verified, .now)
        guard PowerChange.lowPowerMode(setting).isReflected(in: verified) else {
            return .init(.startFailed, String(localized: "macOS did not apply the Low Power Mode change."))
        }
        return nil
    }

    private func sleepDisplay(generation: Int) async -> RemoteFailure? {
        guard commandIsCurrent(generation) else { return .init(.unavailable) }
        do {
            try await DisplaySleep.now()
            return nil
        } catch {
            return .init(.startFailed, String(localized: "macOS could not put the display to sleep."))
        }
    }

    private func extend(_ request: RemoteRequest) -> RemoteFailure? {
        guard let minutes = request.durationMinutes, RemoteRequest.extensions.contains(minutes) else {
            return .init(.invalidRequest)
        }
        guard let session = awake.session, !awake.isChanging else {
            return .init(.startFailed, String(localized: "Keep Awake is not running on this Mac."))
        }
        guard session.deadline != nil else {
            return .init(.startFailed, String(localized: "Keep Awake already runs until it is turned off."))
        }
        let name = request.senderName
        guard awake.extend(byMinutes: minutes, origin: .phone, name: name ?? String(localized: "iPhone")) else {
            return .init(.startFailed, String(localized: "Keep Awake already lasts the longest it can, 12 hours."))
        }
        return nil
    }

    private func start(_ request: RemoteRequest, generation: Int) async -> RemoteFailure? {
        let minutes = request.durationMinutes ?? 0
        guard RemoteRequest.allowedDurations.contains(minutes),
              let duration = KeepAwakeDuration(rawValue: minutes),
              let mode = request.mode.flatMap({ KeepAwakeMode(rawValue: $0.rawValue) }) else {
            return .init(.invalidRequest)
        }
        guard !awake.isActive, !awake.isChanging, !awake.isAwaitingHelperApproval else {
            return .init(.busy)
        }
        if mode == .lidClosed {
            guard closedLidAllowed else {
                return .init(.closedLidNotAllowed)
            }
            do {
                try await helper.requireCurrent()
            } catch {
                return .init(.helperUnavailable)
            }
            // Waiting for the helper leaves time to change either at the Mac.
            guard closedLidAllowed else { return .init(.closedLidNotAllowed) }
            guard !awake.isActive, !awake.isChanging, !awake.isAwaitingHelperApproval else { return .init(.busy) }
        }
        guard commandIsCurrent(generation) else { return .init(.unavailable) }
        let id = UUID().uuidString
        let name = request.senderName
        let task = awake.start(mode: mode, duration: duration, id: id, allowHelperSetup: false,
                               name: name ?? String(localized: "iPhone"), origin: .phone,
                               authorizing: { [weak self] in
                                   guard let self, self.commandIsCurrent(generation) else { return false }
                                   return mode != .lidClosed || self.closedLidAllowed
                               })
        await task?.value
        guard awake.sessionIdentifier == id, awake.isActive else {
            let message = awake.errorMessage ?? String(localized: "Keep Awake could not start.")
            let unattended = KeepAwakeModel.isUnattended(origin: .phone, mode: mode)
            return .init(awake.safety.blockingEvent(unattended: unattended) == nil ? .startFailed : .protection, message)
        }
        return nil
    }

    // MARK: Status

    /// `pmset` is a process spawn, so its answer is reused for a minute unless
    /// the power state changed.
    private func powerSettings() async -> PowerSettings? {
        if let cachedPower, -cachedPower.at.timeIntervalSinceNow < 60 { return cachedPower.settings }
        let settings = await PowerSettingsReader.fetch()
        cachedPower = (settings, .now)
        return settings
    }

    func fullStatus() async -> RemoteStatus {
        await enriched(status())
    }

    private func enriched(_ cheap: RemoteStatus) async -> RemoteStatus {
        var status = cheap
        async let historyTask = chargeHistory()
        let power = await powerSettings()
        let history = await historyTask
        status.chargeHistory = history.isEmpty ? nil : history
        if let power, var battery = status.battery {
            battery.lowPowerPolicy = power.lowPowerMode.map(RemoteStatus.LowPowerPolicy.init)
            if let sourceActive = battery.onAdapter ? power.ac?.lowPowerMode : power.battery?.lowPowerMode {
                battery.lowPowerMode = sourceActive
            }
            status.battery = battery
        }
        return status
    }

    private func reusingEnrichment(_ cheap: RemoteStatus) -> RemoteStatus {
        var status = cheap
        status.chargeHistory = lastStatus?.chargeHistory
        if var battery = status.battery, let last = lastStatus?.battery {
            battery.lowPowerPolicy = last.lowPowerPolicy
            battery.lowPowerMode = last.lowPowerMode
            status.battery = battery
        }
        return status
    }

    func status(at now: Date = Date()) -> RemoteStatus {
        let snapshot = battery()
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let battery = snapshot.flatMap { snapshot -> RemoteStatus.Battery? in
            guard snapshot.batteryInstalled else { return nil }
            let roundedWatts = snapshot.watts.map { ($0 * 10).rounded() / 10 }
            let roundedTemp = snapshot.temperatureC.map { ($0 * 10).rounded() / 10 }
            return .init(
                percent: snapshot.percent,
                isCharging: snapshot.isCharging,
                onAdapter: snapshot.externalConnected,
                minutesRemaining: snapshot.timeRemainingMin,
                healthPercent: snapshot.hasHealthReading ? Int(snapshot.displayHealthPercent.rounded()) : nil,
                lowPowerMode: lowPower,
                watts: roundedWatts,
                adapterWatts: snapshot.adapter?.watts,
                temperatureC: roundedTemp,
                cycleCount: snapshot.cycleCount,
                designCycleCount: snapshot.designCycleCount,
                currentCapacityMah: snapshot.rawCurrentCapacity > 0 ? snapshot.rawCurrentCapacity : nil,
                maxCapacityMah: snapshot.currentMaxCapacity > 0 ? snapshot.currentMaxCapacity : nil,
                designCapacityMah: snapshot.designCapacity > 0 ? snapshot.designCapacity : nil,
                voltageMV: snapshot.voltageMV,
                amperageMA: snapshot.amperageMA,
                adapterName: snapshot.adapter?.name,
                manufactureDate: snapshot.manufactureDate
            )
        }
        let session = awake.session.map { session in
            RemoteStatus.Session(
                mode: RemoteStatus.Mode(rawValue: session.mode.rawValue) ?? .displayMaySleep,
                origin: awake.sessionOrigin, name: automation.activeTaskName ?? awake.sessionName,
                startedAt: session.startedAt, deadline: session.deadline)
        }
        let protection = awake.safety.effectiveConfiguration
        var status = RemoteStatus(
            machineName: SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac",
            readAt: now,
            battery: battery,
            session: session,
            lastEnd: awake.lastEnd,
            network: network.state,
            networkName: network.ssid ?? (network.state == .hotspot ? network.preferredHotspotPhoneName : nil),
            lidClosed: Clamshell.read()?.isClosed,
            thermal: .init(ProcessInfo.processInfo.thermalState),
            protection: .init(
                stopAtPercent: protection.stopOnLowBattery ? protection.effectiveStopPercent : nil,
                warnAtPercent: protection.warnOnLowBattery ? protection.effectiveWarningPercent : nil,
                closedLidAllowed: closedLidAllowed
            ),
            macModel: Self.hardwareModel,
            osVersion: Self.osVersion,
            heartbeatSeconds: RemoteStatus.heartbeat(duringSession: session != nil)
        )
        status.extras = extras
        status.appInfo = RemoteAppInfo.current(minimumPeerVersion: RemoteCompatibility.minimumPhone)
        status.sleptAt = sleptAt
        if let nearbyCredential {
            status.nearbyProtocol = 1
            status.nearbyID = nearbyCredential.discoveryID
        }
        return status
    }

    private static let osVersion: String = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(version.majorVersion).\(version.minorVersion)\(version.patchVersion > 0 ? ".\(version.patchVersion)" : "")"
    }()

    /// "MacBook Pro (14-inch, 2023)", as macOS names this hardware.
    private static let hardwareModel: String? = {
        let product = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        defer { if product != IO_OBJECT_NULL { IOObjectRelease(product) } }
        if product != IO_OBJECT_NULL,
           let data = IORegistryEntryCreateCFProperty(product, "product-name" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Data {
            let name = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
            if !name.isEmpty { return name }
        }
        let identifier = IssueReporter.hardwareModel
        return identifier == "unknown" ? nil : identifier
    }()
}

private extension RemoteAccessModel {
    /// Kept with the hardware it was made on, so a Mac set up from another
    /// Mac's backup shares as itself instead of answering for that Mac.
    static func savedMacID() -> String {
        let defaults = UserDefaults.standard
        let hardware = platformUUID()
        if let saved = defaults.string(forKey: Prefs.remoteMacID) {
            let owner = defaults.string(forKey: Prefs.remoteMacHardware)
            // An ID saved before the hardware was recorded stays with this Mac.
            if owner == nil { defaults.set(hardware, forKey: Prefs.remoteMacHardware) }
            if owner == nil || hardware == nil || owner == hardware { return saved }
        }
        let id = UUID().uuidString
        defaults.set(id, forKey: Prefs.remoteMacID)
        defaults.set(hardware, forKey: Prefs.remoteMacHardware)
        return id
    }

    static func platformUUID() -> String? {
        let expert = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard expert != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(expert) }
        return IORegistryEntryCreateCFProperty(expert, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
    }
}

extension Notification.Name {
    /// Posted by the app delegate when iCloud reports a change.
    static let battisticsRemotePush = Notification.Name("battisticsRemotePush")
}

private extension RemoteStatus.LowPowerPolicy {
    init(_ setting: LowPowerModeSetting) {
        self = switch setting {
        case .never: .never
        case .onlyOnBattery: .onlyOnBattery
        case .onlyOnPowerAdapter: .onlyOnAdapter
        case .always: .always
        }
    }

    var setting: LowPowerModeSetting {
        switch self {
        case .never: .never
        case .onlyOnBattery: .onlyOnBattery
        case .onlyOnAdapter: .onlyOnPowerAdapter
        case .always: .always
        }
    }
}
