import SwiftUI

struct AboutSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(UpdaterModel.self) private var updater
    @State private var showingReport = false

    static var versionString: String { IssueReporter.appVersion }

    /// Looked up once when the pane appears rather than per redraw: it hits
    /// the filesystem, and a crash that happened before launch will not
    /// appear while the window is open.
    @State private var crashReport: URL?

    var body: some View {
        @Bindable var updater = updater
        return Form {
            Section {
                VStack(spacing: 10) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 76, height: 76)
                    VStack(spacing: 2) {
                        Text("Battistics")
                            .font(.title2.weight(.semibold))
                        Text("Version \(Self.versionString)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("Battery statistics for the Mac. Free and open source.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text(verbatim: "Created by Dogu Yilmaz")
                        .font(.callout)
                    HStack(spacing: 14) {
                        if let url = URL(string: "https://github.com/doguyilmaz") {
                            Link(destination: url) { Text(verbatim: "@doguyilmaz") }
                        }
                        if let url = URL(string: "https://battistics.doguyilmaz.com") {
                            Link("Website", destination: url)
                        }
                        if let url = URL(string: "https://github.com/doguyilmaz/battistics") {
                            Link("GitHub", destination: url)
                        }
                        if let url = URL(
                            string: "https://github.com/doguyilmaz/battistics/blob/main/CHANGELOG.md") {
                            Link("Changelog", destination: url)
                        }
                        if let url = URL(string: "https://github.com/doguyilmaz/battistics/blob/main/LICENSE") {
                            Link("MIT License", destination: url)
                        }
                    }
                    .font(.callout)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
            Section("Support") {
                if let crashReport {
                    Label {
                        Text(CrashWatch.description(of: crashReport))
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    .font(.callout)
                }
                LabeledContent {
                    Button("Report a Problem…") { showingReport = true }
                } label: {
                    Text("Found a bug, or something behaving oddly?")
                        .font(.callout)
                }
            }
            Section {
                Toggle("Check for updates automatically", isOn: $updater.automaticallyChecksForUpdates)
                Toggle("Download updates automatically", isOn: $updater.automaticallyDownloadsUpdates)
                LabeledContent {
                    Button("Check Now") {
                        updater.checkForUpdates()
                    }
                    .disabled(!updater.canCheckForUpdates)
                } label: {
                    Text(lastCheckedText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } header: {
                InfoHeader("Updates", info: "Battery history stays on this Mac. Optional iPhone sharing sends the last 24 hours of charge and uses private iCloud and encrypted nearby Bluetooth or local-network connections. Update checks use GitHub. No analytics or tracking.")
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showingReport) {
            ReportProblemSheet(crashReport: crashReport)
        }
        .onAppear {
            crashReport = CrashWatch.latestReport()
            presentRequestedReport()
        }
        // The popover and the Help menu ask for the sheet by setting this.
        .onChange(of: model.reportRequested) { presentRequestedReport() }
    }

    /// Sparkle checks daily, counted from the last check rather than from
    /// launch, so "never" here means it has not run yet, not that it is off.
    private var lastCheckedText: String {
        guard let date = updater.lastCheckDate else {
            return String(localized: "Checked automatically every 24 hours")
        }
        return String(
            localized: "Last checked \(date.formatted(.relative(presentation: .named)))")
    }

    private func presentRequestedReport() {
        guard model.reportRequested else { return }
        model.reportRequested = false
        showingReport = true
    }
}
