import AppKit
import BattisticsCore
import IOKit.pwr_mgt
import SwiftUI

/// Runs with a separate bundle identifier and temporary socket. It acquires
/// short-lived idle/display assertions only; it never installs a helper or
/// enables closed-lid mode on the development Mac.
@main
@MainActor
struct AutomationHarness {
    static func main() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        UserDefaults.standard.setVolatileDomain([
            Prefs.keepAwakeWarnOnLowBattery: false, Prefs.keepAwakeStopOnLowBattery: false,
            Prefs.keepAwakeStopOnThermalPressure: false, Prefs.automationClosedLidAllowed: false,
            Prefs.powerSamplingEnabled: false, Prefs.hasSeenTour: true,
        ], forName: UserDefaults.argumentDomain)
        Prefs.registerDefaults()
        let helper = PowerHelperClient()
        let awake = KeepAwakeModel(helper: helper)
        let endpoint = LocalAutomationEndpoint(directory: "/private/tmp/battistics-app-test-\(UUID())")
        let automation = AutomationModel(awake: awake, helper: helper, endpoint: endpoint, initiallyEnabled: true)
        try await eventually { automation.isListening }
        let first = LocalAutomationClient(endpoint: endpoint), other = LocalAutomationClient(endpoint: endpoint)

        let invalid = try await first.request(.init(.start, name: "Unbounded", durationMinutes: 0))
        precondition(invalid.error?.code == .invalidRequest && !awake.isActive)
        let closedLid = try await first.request(.init(.start, name: "Closed lid", mode: "lidClosed", durationMinutes: 15))
        precondition(closedLid.error?.code == .closedLidNotAllowed && !awake.isActive)

        let start = try await first.request(.init(.start, name: "Build the project", durationMinutes: 15))
        let id = try require(start.status?.sessionID)
        precondition(awake.isActive && awake.displayedMode == .displayMaySleep)
        precondition(automation.activeTaskName == "Build the project")
        precondition(automation.activeSource == .mcp)
        precondition(awake.start(profile: .overnight) == nil)
        let deadline = awake.session?.deadline
        let heartbeat = try await first.request(.init(.heartbeat, sessionID: id))
        precondition(heartbeat.status?.sessionID == id && awake.session?.deadline == deadline)
        let foreignStatus = try await other.request(.init(.status))
        precondition(foreignStatus.status?.owner == .anotherClient && foreignStatus.status?.sessionID == nil)
        let foreignStop = try await other.request(.init(.stop, sessionID: id))
        precondition(foreignStop.error?.code == .notOwner && awake.isActive)
        let conflict = try await other.request(.init(.start, name: "Another build", durationMinutes: 15))
        precondition(conflict.error?.code == .busy && awake.session?.deadline == deadline)
        awake.stop()
        precondition(automation.activeTaskName == nil && automation.activeSource == nil)
        let lateHeartbeat = try await first.request(.init(.heartbeat, sessionID: id))
        precondition(lateHeartbeat.error?.code == .inactive && !awake.isActive)

        let savedMode = awake.mode, savedDuration = awake.duration
        let protection = awake.safety.configuration
        for profile in KeepAwakeProfile.allCases {
            await awake.start(profile: profile)?.value
            precondition(awake.isActive && awake.sessionName == profile.title)
            precondition(awake.session?.mode == profile.mode && awake.session?.duration == profile.duration)
            precondition(awake.session?.deadline != nil && profile.mode != .lidClosed)
            precondition(awake.mode == savedMode && awake.duration == savedDuration)
            precondition(awake.safety.configuration == protection)
            awake.stop()
            precondition(awake.sessionName == nil)
        }

        await awake.start(mode: .displayMaySleep, duration: .indefinite)?.value
        let retimedID = awake.sessionIdentifier
        awake.displayedDuration = .fifteenMinutes
        let remaining = awake.remaining() ?? 0
        precondition(awake.sessionIdentifier == retimedID && awake.session?.duration == .fifteenMinutes)
        precondition(remaining > 14 * 60 && remaining <= 15 * 60)
        awake.stop()
        awake.duration = savedDuration

        await awake.start(mode: .displayMaySleep, duration: .fifteenMinutes)?.value
        let manualID = awake.sessionIdentifier
        let manualConflict = try await first.request(.init(.start, name: "Replace manual", durationMinutes: 15))
        let manualStop = try await first.request(.init(.stop, sessionID: id))
        precondition(manualConflict.error?.code == .busy && manualStop.error?.code == .inactive)
        automation.enabled = false
        try await eventually { !automation.isListening }
        precondition(awake.isActive && awake.sessionIdentifier == manualID)
        awake.stop()
        automation.enabled = true
        try await eventually { automation.isListening }
        await first.close()
        await other.close()

        let newClient = LocalAutomationClient(endpoint: endpoint)
        let owned = try await newClient.request(.init(.start, name: "Disconnect test", durationMinutes: 15))
        precondition(owned.status?.active == true)
        await newClient.close()
        try await eventually { !awake.isActive && automation.activeTaskName == nil }

        let takeover = try await newClient.request(.init(.start, name: "User mode takeover", durationMinutes: 15))
        let takeoverID = try require(takeover.status?.sessionID)
        // The saved mode is displayOn; selecting it must still change the live
        // automation mode even though the saved preference has not changed.
        awake.displayedMode = .displayOn
        precondition(awake.isChanging && holdsAssertion(), "Switching modes must not let the Mac sleep in between")
        try await eventually { !awake.isChanging }
        precondition(awake.session?.mode == .displayOn && automation.activeTaskName == nil)
        let staleStop = try await newClient.request(.init(.stop, sessionID: takeoverID))
        precondition(staleStop.error?.code == .inactive && awake.isActive)
        awake.displayedMode = .displayMaySleep
        precondition(awake.isChanging && holdsAssertion())
        awake.stop()
        precondition(!holdsAssertion(), "Stopping during a switch must release the assertion it kept")
        try await eventually { !awake.isChanging }
        precondition(!awake.isActive && !holdsAssertion())
        awake.mode = savedMode

        let retimeTakeover = try await newClient.request(.init(.start, name: "User duration takeover", durationMinutes: 15))
        let retimeTakeoverID = try require(retimeTakeover.status?.sessionID)
        awake.displayedDuration = .oneHour
        precondition(awake.session?.duration == .oneHour && automation.activeTaskName == nil)
        let retimedStop = try await newClient.request(.init(.stop, sessionID: retimeTakeoverID))
        precondition(retimedStop.error?.code == .inactive && awake.isActive)
        awake.stop()
        awake.duration = savedDuration

        _ = try await newClient.request(.init(.start, name: "Protection test", durationMinutes: 15))
        // Exercise the same stop callback used by real battery/thermal policy
        // events, without draining the battery or changing notification access.
        awake.safety.onStop?(.thermalStop)
        precondition(!awake.isActive && automation.activeTaskName == nil)

        _ = try await newClient.request(.init(.start, name: "Build the project", durationMinutes: 15, source: .command))
        precondition(automation.activeSource == .command)
        try await capture(automation, awake: awake)
        automation.enabled = false
        precondition(!awake.isActive)
        try await eventually { !automation.isListening }
        await newClient.close()
        try FileManager.default.removeItem(atPath: endpoint.directory)
        print("PASS: ownership, profiles, source labels, manual takeover, stale messages, disconnect, protection, and UI")
    }

    private static func require<T>(_ value: T?) throws -> T {
        guard let value else { throw CocoaError(.coderValueNotFound) }
        return value
    }

    private static func holdsAssertion() -> Bool {
        var assertions: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&assertions) == kIOReturnSuccess,
              let byProcess = assertions?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return false }
        return byProcess[NSNumber(value: getpid())]?.contains {
            $0[kIOPMAssertionNameKey as String] as? String == "Battistics Keep Awake"
        } == true
    }

    private static func eventually(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(predicate(), "Expected app lifecycle transition within two seconds")
    }

    private static func capture(_ automation: AutomationModel, awake: KeepAwakeModel) async throws {
        try await render(DeveloperPane().environment(automation),
                         name: "automation", width: 680, height: 760)
        let directory = URL(fileURLWithPath: "/private/tmp/battistics-automation-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(historyDirectory: directory)
        let network = NetworkMonitor()
        try await render(Form {
            Section("Current session") { KeepAwakeSessionCard() }
            KeepAwakeProfiles()
            KeepAwakeSafetySettings()
        }.formStyle(.grouped).environment(automation).environment(awake).environment(model).environment(network),
                         name: "profiles", width: 680, height: 850)
        try await render(KeepAwakeSessionCard().padding(14).environment(automation).environment(awake)
                            .environment(model).environment(network),
                         name: "session-card", width: 340, height: 160)
    }

    private static func render(_ view: some View, name: String, width: CGFloat, height: CGFloat) async throws {
        let host = NSHostingView(rootView: view.frame(width: width, height: height))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        let bitmap = try require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let language = Bundle.main.preferredLocalizations.first ?? "en"
        try require(bitmap.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: "/private/tmp/battistics-\(name)-\(language).png"))
        window.close()
    }
}
