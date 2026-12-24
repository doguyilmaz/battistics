import AppKit
import BattisticsCore
import Foundation
import Observation

/// Single source of truth for UI state. Consumes core event streams and
/// owns the recording pipeline. Kept deliberately thin: all logic that can
/// be pure lives in BattisticsCore where it is unit-tested.
@MainActor
@Observable
final class AppModel {
    private(set) var snapshot: BatterySnapshot?
    /// Latest successful registry read, separate from value-only snapshot deduplication.
    private(set) var powerFlowReadAt: Date?
    private(set) var lastUnplugDate: Date?
    private(set) var sparkline: [SeriesPoint] = []
    /// Which dashboard pane is showing; settable from the popover and the
    /// Settings menu command so they can deep-link into the window.
    var dashboardPane: DashboardPane = .overview
    /// The About pane presents the report sheet and clears this.
    var reportRequested = false
    var tourRequested = false
    /// macOS's own health verdict, fetched lazily once per launch.
    private(set) var appleHealth: AppleHealthInfo?
    @ObservationIgnored private var appleHealthTask: Task<Void, Never>?
    @ObservationIgnored private var recordedHealthDay: Date?
    @ObservationIgnored private var dailyHealthTask: Task<Void, Never>?
    @ObservationIgnored private var sparklineGeneration: UInt = 0
    @ObservationIgnored private var isDeletingHistory = false

    let history: HistoryStore

    @ObservationIgnored private let monitor = PowerSourceMonitor()
    @ObservationIgnored private let alertDispatcher = AlertDispatcher.shared
    /// Kept across launches, or a relaunch at 100% would announce the full charge again.
    @ObservationIgnored private var alertState = UserDefaults.standard.data(forKey: Prefs.alertState)
        .flatMap { try? JSONDecoder().decode(AlertState.self, from: $0) } ?? AlertState()
    @ObservationIgnored private var monitorTask: Task<Void, Never>?
    @ObservationIgnored private var lastPowerSampleAt: Date?
    @ObservationIgnored private var visibleSamplingTask: Task<Void, Never>?
    @ObservationIgnored private var visibleSamplingInterval: Duration?
    @ObservationIgnored private var visibleSensorConsumers: [UUID: Duration] = [:]
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var defaultsObserver: NSObjectProtocol?
    /// Baseline for transition detection, updated only when a transition is
    /// handled so no read path can mask another's changes.
    @ObservationIgnored private var lastTransitionSnapshot: BatterySnapshot?
    /// Injectable for tests; production reads IOKit.
    @ObservationIgnored private let batteryProvider: () -> BatterySnapshot?
    @ObservationIgnored private let onBatteryReading: (BatterySnapshot?) -> Void
    @ObservationIgnored private let suppressLowBatteryNotification: () -> Bool

    init(
        historyDirectory: URL? = nil,
        batteryProvider: @escaping () -> BatterySnapshot? = {
            BatteryReader.read(includePowerFlow: UserDefaults.standard.bool(forKey: Prefs.showPowerFlow))
        },
        onBatteryReading: @escaping (BatterySnapshot?) -> Void = { _ in },
        suppressLowBatteryNotification: @escaping () -> Bool = { false }
    ) {
        self.batteryProvider = batteryProvider
        self.onBatteryReading = onBatteryReading
        self.suppressLowBatteryNotification = suppressLowBatteryNotification
        Prefs.registerDefaults()
        let directory =
            historyDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Battistics", isDirectory: true)
        history = HistoryStore(directory: directory)

        refreshSensors()
        startMonitoring()
        observeWake()
        observeDefaults()
        observePaneLinks()
        // Deferred: NSApplication does not exist yet during App.init.
        Task { @MainActor [weak self] in
            self?.applyActivationPolicy()
            self?.applyAppIcon()
        }

        let launchUnplugDate = lastUnplugDate
        Task { [weak self] in
            guard let self else { return }
            await self.history.runRetention()
            if let launchUnplugDate,
                self.snapshot?.externalConnected == false,
                self.lastUnplugDate == launchUnplugDate,
                let storedUnplug = await self.history.lastUnplugDate(currentPercent: self.snapshot?.percent),
                self.snapshot?.externalConnected == false,
                self.lastUnplugDate == launchUnplugDate {
                // Restore the real unplug moment across relaunches, both for
                // the UI and for the on-battery duration alert. A live AC
                // transition while reading history starts a different session.
                self.lastUnplugDate = storedUnplug
                self.alertState.restoreUnplug(storedUnplug)
            }
        }
    }

    // MARK: - Live data

    /// Re-reads the battery and funnels the result through the single
    /// ingestion point. Safe to call from any path, any frequency.
    func refreshSensors() {
        guard let current = batteryProvider() else {
            onBatteryReading(nil)
            if snapshot != nil { snapshot = nil }
            powerFlowReadAt = nil
            return
        }
        ingest(current)
    }

    /// Registers a visible view for the lifetime of its SwiftUI task. All
    /// windows share one poll at the fastest requested cadence; cancellation
    /// removes the request even when SwiftUI retains the hidden view.
    func refreshSensorsWhileVisible(every interval: Duration) async {
        guard !Task.isCancelled, interval > .zero else { return }
        let id = UUID()
        let (lifetime, continuation) = AsyncStream<Void>.makeStream()
        visibleSensorConsumers[id] = interval
        updateVisibleSampling()
        defer {
            continuation.finish()
            visibleSensorConsumers.removeValue(forKey: id)
            updateVisibleSampling()
        }
        // AsyncStream suspends without a timer and ends when this consumer's
        // task is cancelled. The model's one shared task owns all polling.
        for await _ in lifetime {}
    }

    private func updateVisibleSampling() {
        let interval = visibleSensorConsumers.values.min()
        guard interval != visibleSamplingInterval else { return }
        visibleSamplingTask?.cancel()
        visibleSamplingTask = nil
        visibleSamplingInterval = interval
        guard let interval else { return }
        refreshSensors()
        visibleSamplingTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval, tolerance: interval / 10)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.refreshSensors()
            }
        }
    }

    /// Every snapshot from every source passes through here, so state
    /// transitions are recorded and alerted no matter which path (power
    /// event, UI poll, background sampler) observed them first.
    private func ingest(_ current: BatterySnapshot) {
        onBatteryReading(current)
        powerFlowReadAt = current.powerFlow?.readAt
        let previous = lastTransitionSnapshot
        // Timestamp-only changes do not affect battery presentation. Alerts
        // and recording still consume every reading with its actual time.
        if snapshot?.hasSameReadings(as: current) != true {
            snapshot = current
        }
        evaluateAlerts(for: current)
        maybeRecordDailyHealth(current)
        maybeRecordPowerSample(current)

        // A steady state still gets a sample before the history's sleep cap,
        // or hours at 100% would count as minutes.
        let heartbeatDue = previous.map {
            current.timestamp.timeIntervalSince($0.timestamp) >= HistoryMath.maxGapSeconds * 2 / 3
        } ?? true
        let changed =
            heartbeatDue
            || previous?.percent != current.percent
            || previous?.externalConnected != current.externalConnected
            || previous?.isCharging != current.isCharging
        guard changed else { return }
        lastTransitionSnapshot = current

        trackUnplug(previous: previous, current: current)
        let sample = ChargeSample(
            date: current.timestamp,
            percent: current.percent,
            externalConnected: current.externalConnected,
            isCharging: current.isCharging
        )
        Task { [weak self] in
            await self?.history.recordChargeSample(sample)
        }
    }

    func loadAppleHealthIfNeeded() {
        guard appleHealth == nil, appleHealthTask == nil else { return }
        appleHealthTask = Task { [weak self] in
            let info = await AppleHealthReader.fetch()
            self?.appleHealth = info ?? AppleHealthInfo(maximumCapacityPercent: nil, condition: nil)
        }
    }

    func loadSparkline() async {
        sparklineGeneration &+= 1
        let generation = sparklineGeneration
        let now = Date()
        let points = await history.chargeSeries(
            from: now.addingTimeInterval(-24 * 3600), to: now, bucketSeconds: 600)
        guard generation == sparklineGeneration else { return }
        sparkline = points
    }

    func deleteHistory() async throws {
        guard !isDeletingHistory else { return }
        isDeletingHistory = true
        defer { isDeletingHistory = false }
        await dailyHealthTask?.value
        try await history.deleteAllHistory()
        recordedHealthDay = nil
        sparklineGeneration &+= 1
        sparkline = []
    }

    private func startMonitoring() {
        let events = monitor.start()
        monitorTask = Task { [weak self] in
            for await _ in events {
                self?.refreshSensors()
            }
        }
    }

    private func trackUnplug(previous: BatterySnapshot?, current: BatterySnapshot) {
        if current.externalConnected {
            lastUnplugDate = nil
        } else if previous?.externalConnected != false || current.percent > (previous?.percent ?? 100) + 2 {
            // A clear rise on battery means it charged while asleep: a new session.
            lastUnplugDate = Date()
        }
    }

    // MARK: - Background power sampling

    /// Power samples ride on the sensor reads that already happen, at least
    /// every 15 seconds, instead of a second timer reading the battery again.
    func samplePowerOnNextRead() {
        lastPowerSampleAt = nil
    }

    private func maybeRecordPowerSample(_ current: BatterySnapshot) {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Prefs.powerSamplingEnabled),
              current.batteryInstalled, let watts = current.watts else { return }
        let interval = max(defaults.double(forKey: Prefs.powerSamplingInterval), 30)
        if let last = lastPowerSampleAt, current.timestamp.timeIntervalSince(last) < interval * 0.9 { return }
        lastPowerSampleAt = current.timestamp
        Task { [weak self] in
            await self?.history.recordPowerSample(
                date: current.timestamp,
                watts: abs(watts),
                volts: current.voltageMV.map { Double($0) / 1000 },
                amps: current.amperageMA.map { Double($0) / 1000 },
                temperatureC: current.temperatureC
            )
        }
    }

    // MARK: - Alerts and health snapshots

    private func evaluateAlerts(for snapshot: BatterySnapshot) {
        let before = alertState
        let alerts = AlertRules.evaluate(
            snapshot: snapshot, config: Prefs.alertConfig(), state: &alertState)
        if alertState != before {
            UserDefaults.standard.set(try? JSONEncoder().encode(alertState), forKey: Prefs.alertState)
        }
        for alert in alerts {
            // The session-specific notice already explains the upcoming stop.
            // Keep evaluating general alert state without sending two banners.
            if case .lowBattery = alert, suppressLowBatteryNotification() { continue }
            alertDispatcher.deliver(alert)
        }
    }

    private func maybeRecordDailyHealth(_ snapshot: BatterySnapshot) {
        guard !isDeletingHistory else { return }
        guard snapshot.batteryInstalled, snapshot.hasHealthReading else { return }
        let day = Calendar.current.startOfDay(for: snapshot.timestamp)
        guard recordedHealthDay != day, dailyHealthTask == nil else { return }
        dailyHealthTask = Task { [weak self] in
            guard let self else { return }
            defer { self.dailyHealthTask = nil }
            if await self.history.hasHealthSnapshot(forDay: snapshot.timestamp) {
                self.recordedHealthDay = day
                return
            }
            // Piggyback retention on the daily snapshot so long-running
            // sessions keep compacting without a relaunch.
            await self.history.runRetention()
            let baseline = await self.history.recordHealthSnapshot(
                date: snapshot.timestamp,
                healthPercent: snapshot.healthPercent,
                rawMaxCapacity: snapshot.rawMaxCapacity,
                nominalCapacity: snapshot.nominalCapacity,
                designCapacity: snapshot.designCapacity,
                cycleCount: snapshot.cycleCount
            )
            // The store may fail to persist (for example, a full disk). Do
            // not cache success or emit a health alert for an unwritten row.
            guard await self.history.hasHealthSnapshot(forDay: snapshot.timestamp) else { return }
            self.recordedHealthDay = day
            let enabled = UserDefaults.standard.bool(forKey: Prefs.alertHealthDropEnabled)
            let defaults = UserDefaults.standard
            var lastAlerted = defaults.object(forKey: Prefs.alertHealthLastAlerted) as? Double
            // A recovered or replaced battery starts over.
            if let last = lastAlerted, BatteryHealth.display(snapshot.healthPercent) > last + AlertRules.healthDeclineMargin {
                lastAlerted = nil
                defaults.removeObject(forKey: Prefs.alertHealthLastAlerted)
            }
            if let alert = AlertRules.healthDropAlert(
                baseline: baseline, current: snapshot.healthPercent, enabled: enabled, lastAlerted: lastAlerted) {
                if case .healthDropped(_, let to) = alert { defaults.set(to, forKey: Prefs.alertHealthLastAlerted) }
                self.alertDispatcher.deliver(alert)
            }
        }
    }

    /// battistics://dashboard/<pane> deep links, forwarded by the app
    /// delegate.
    private func observePaneLinks() {
        NotificationCenter.default.addObserver(
            forName: .battisticsSelectPane, object: nil, queue: .main
        ) { [weak self] notification in
            let raw = notification.userInfo?["pane"] as? String
            Task { @MainActor in
                if let raw, let pane = DashboardPane(rawValue: raw) {
                    self?.dashboardPane = pane
                }
            }
        }
    }

    private func observeWake() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshSensors()
            }
        }
    }

    /// Keeps the app reachable: if both the menu bar icon and the Dock icon
    /// end up disabled (e.g. the user Cmd-drags the icon off the menu bar),
    /// force the Dock icon back on.
    private func observeDefaults() {
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // Deferred out of the notification callback: defaults change
            // notifications can fire inside NSApplication's own init.
            Task { @MainActor in
                let defaults = UserDefaults.standard
                if !defaults.bool(forKey: Prefs.showMenuBarIcon),
                    !defaults.bool(forKey: Prefs.showDockIcon) {
                    defaults.set(true, forKey: Prefs.showDockIcon)
                }
                self?.applyActivationPolicy()
            }
        }
    }

    // MARK: - Dock icon policy

    /// Applies the chosen app icon to the Dock and Cmd-Tab at runtime.
    /// Finder always shows the bundle's default icon; that is a macOS limit.
    func applyAppIcon() {
        guard let app = NSApp else { return }
        let style = AppIconStyle(
            rawValue: UserDefaults.standard.string(forKey: Prefs.appIconStyle) ?? ""
        ) ?? .original
        app.applicationIconImage = style == .original ? nil : style.dockImage
    }

    /// The Dock icon strictly follows the preference. Windows open fine
    /// under the accessory policy, they just do not appear in Cmd-Tab.
    func applyActivationPolicy() {
        // Never force-create the application object here: this can run
        // while NSApplication is still initializing (UserDefaults writes
        // during its init post notifications), and touching
        // NSApplication.shared reentrantly asserts. Once the app exists,
        // NSApp is non-nil and this becomes effective.
        guard let app = NSApp else { return }
        let showDock = UserDefaults.standard.bool(forKey: Prefs.showDockIcon)
        let policy: NSApplication.ActivationPolicy = showDock ? .regular : .accessory
        if app.activationPolicy() != policy {
            // AppKit may hide/order out windows while changing accessory
            // status. Preserve only our visible document windows, never the
            // transient MenuBarExtra panel or a minimized window.
            let windows = app.windows.filter {
                $0.isVisible && !$0.isMiniaturized && $0.styleMask.contains(.titled)
                    && !($0 is NSPanel)
            }
            let keyWindow = app.keyWindow
            let wasActive = app.isActive
            guard app.setActivationPolicy(policy) else { return }
            for window in windows {
                window.hidesOnDeactivate = false
                window.orderFront(nil)
            }
            if wasActive, let keyWindow, windows.contains(keyWindow) {
                app.activate(ignoringOtherApps: true)
                keyWindow.makeKeyAndOrderFront(nil)
            }
        }
    }
}

extension AppModel {
    func timeOnBattery(at date: Date) -> String {
        guard let unplugged = lastUnplugDate else { return "—" }
        return Formatting.duration(minutes: max(Int(date.timeIntervalSince(unplugged) / 60), 0))
    }
}

extension BatterySnapshot {
    /// The one line under the charge in the popover and the dashboard.
    var statusLine: String {
        if isCharging {
            if let minutes = timeRemainingMin {
                return String(localized: "Charging · \(Formatting.clock(minutes: minutes)) until full")
            }
            return String(localized: "Charging")
        }
        if externalConnected {
            return fullyCharged || percent >= 100
                ? String(localized: "Fully charged · plugged in")
                : String(localized: "Plugged in · charging on hold")
        }
        if let minutes = timeRemainingMin {
            return String(localized: "On battery · \(Formatting.clock(minutes: minutes)) remaining")
        }
        return String(localized: "On battery")
    }
}

extension Notification.Name {
    static let battisticsSelectPane = Notification.Name("battisticsSelectPane")
}
