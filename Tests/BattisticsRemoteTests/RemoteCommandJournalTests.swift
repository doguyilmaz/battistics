import Foundation
import Testing
@testable import BattisticsRemote

@Suite("Durable command admission")
struct RemoteCommandJournalTests {
    @Test func cancellationBeforeAdmissionLeavesNoUncertainCommand() async throws {
        let url = Self.path()
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = RemoteCommandJournal(url: url)
        let request = RemoteRequest(operation: .start)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await journal.claim(request)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        guard case .execute = try await journal.claim(request) else {
            Issue.record("A cancelled task persisted an uncertain admission"); return
        }
    }
    private static func path() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("battistics-journal-\(UUID()).json") }

    @Test func accountsCannotReadOrCompleteEachOthersCommandResults() async throws {
        let url = Self.path()
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = RemoteCommandJournal(url: url)
        let request = RemoteRequest(operation: .extend, durationMinutes: 30)
        _ = try await journal.claim(request, accountID: "account-a")
        try await journal.complete(.init(id: request.id, failure: nil), accountID: "account-a")
        await #expect(throws: NearbyError.self) {
            try await journal.complete(.init(id: request.id, failure: .init(.busy)), accountID: "account-b")
        }
        guard case .execute = try await journal.claim(request, accountID: "account-b") else {
            Issue.record("Account B inherited account A's result"); return
        }
        try await journal.complete(.init(id: request.id, failure: .init(.busy)), accountID: "account-b")
        guard case .completed(let result) = try await journal.claim(request, accountID: "account-a") else {
            Issue.record("Returning to account A would execute the change twice"); return
        }
        #expect(result.failure == nil)
        let revision = try await journal.nextRevision()
        #expect(try await RemoteCommandJournal(url: url).nextRevision() > revision)
    }

    @Test func aLostReplyReturnsTheSavedResultAfterRelaunch() async throws {
        let url = Self.path()
        defer { try? FileManager.default.removeItem(at: url) }
        let request = RemoteRequest(operation: .extend, durationMinutes: 30)
        let first = RemoteCommandJournal(url: url)
        guard case .execute = try await first.claim(request) else { Issue.record("Not admitted"); return }
        try await first.complete(.init(id: request.id, failure: nil))
        let relaunched = RemoteCommandJournal(url: url)
        guard case .completed(let result) = try await relaunched.claim(request) else { Issue.record("Command would run again"); return }
        #expect(result.id == request.id && result.failure == nil)
    }

    @Test func anInterruptedCommandIsNotAutomaticallyReplayed() async throws {
        let url = Self.path()
        defer { try? FileManager.default.removeItem(at: url) }
        let request = RemoteRequest(operation: .start)
        _ = try await RemoteCommandJournal(url: url).claim(request)
        guard case .uncertain = try await RemoteCommandJournal(url: url).claim(request) else {
            Issue.record("A crash between admission and completion must not repeat the side effect"); return
        }
    }

    @Test func anIDCannotBeReusedForDifferentArguments() async throws {
        let url = Self.path()
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = RemoteCommandJournal(url: url)
        var request = RemoteRequest(operation: .extend, durationMinutes: 30)
        _ = try await journal.claim(request)
        request.durationMinutes = 60
        await #expect(throws: NearbyError.self) { try await journal.claim(request) }
    }

    @Test func oldAndImplausiblyFutureCommandsAreRejected() async {
        let now = Date()
        for sentAt in [now.addingTimeInterval(-RemoteRequest.lifetime), now.addingTimeInterval(31)] {
            let url = Self.path()
            defer { try? FileManager.default.removeItem(at: url) }
            await #expect(throws: NearbyError.self) {
                try await RemoteCommandJournal(url: url).claim(.init(operation: .stop, sentAt: sentAt), at: now)
            }
        }
    }

    @Test func revisionsAdvanceAcrossRelaunches() async throws {
        let url = Self.path()
        defer { try? FileManager.default.removeItem(at: url) }
        let first = RemoteCommandJournal(url: url)
        let now = Date(timeIntervalSince1970: 1_000)
        #expect(try await first.nextRevision(at: now) == 1_000)
        #expect(try await first.nextRevision(at: now) == 1_001)
        // A clock set back must not make the next status look old.
        let relaunched = RemoteCommandJournal(url: url)
        #expect(try await relaunched.nextRevision(at: now.addingTimeInterval(-500)) == 1_002)
        #expect(try await relaunched.nextRevision(at: now.addingTimeInterval(60)) == 1_060)
    }

    @Test(arguments: ["", "{", "[]", String(repeating: " ", count: 1024 * 1024 + 1)])
    func anUnreadableFileIsReplacedAndStillOutranksEarlierRevisions(contents: String) async throws {
        let url = Self.path()
        defer { try? FileManager.default.removeItem(at: url) }
        let now = Date()
        let before = try await RemoteCommandJournal(url: url).nextRevision(at: now)
        try Data(contents.utf8).write(to: url)

        let journal = RemoteCommandJournal(url: url)
        #expect(try await journal.nextRevision(at: now.addingTimeInterval(5)) > before)
        let request = RemoteRequest(operation: .stop, sentAt: now.addingTimeInterval(36))
        let later = now.addingTimeInterval(37)
        guard case .execute = try await journal.claim(request, at: later) else { Issue.record("Not admitted"); return }
        guard case .uncertain = try await RemoteCommandJournal(url: url).claim(request, at: later) else {
            Issue.record("The replaced file does not persist admissions"); return
        }
        // The lost file may have held their results, also after another relaunch
        // and when the phone's clock runs ahead.
        for (journal, offset) in [(journal, 0.0), (RemoteCommandJournal(url: url), 30)] {
            let earlier = RemoteRequest(operation: .extend, durationMinutes: 30, sentAt: now.addingTimeInterval(offset))
            guard case .uncertain = try await journal.claim(earlier, at: later) else {
                Issue.record("A command from before the damage could run twice"); return
            }
        }
    }

    @Test func failedPersistenceDoesNotAdmitOrConsumeACommand() async throws {
        let parent = Self.path()
        try Data([1]).write(to: parent)
        defer { try? FileManager.default.removeItem(at: parent) }
        let journal = RemoteCommandJournal(url: parent.appendingPathComponent("journal.json"))
        let request = RemoteRequest(operation: .extend, durationMinutes: 30)
        await #expect(throws: (any Error).self) { try await journal.claim(request) }
        try FileManager.default.removeItem(at: parent)
        guard case .execute = try await journal.claim(request) else { Issue.record("Failed save consumed the ID"); return }
    }
}
