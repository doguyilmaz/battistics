import Foundation

/// A phone asked the Mac to sleep, and the Mac answers before it does. The
/// request ends when the phone stops waiting: a Mac that comes back online
/// hours later must not sleep because of it, nor refuse other commands until
/// then.
public struct RemotePendingSleep: Sendable, Equatable {
    public let commandID: String
    private let sentAt: Date

    /// A phone's clock may run ahead, which must not make its request last longer.
    public init(commandID: String, sentAt: Date, receivedAt: Date = .now) {
        self.commandID = commandID
        self.sentAt = min(sentAt, receivedAt)
    }

    public func isCurrent(at now: Date = .now) -> Bool {
        abs(now.timeIntervalSince(sentAt)) < RemoteRequest.answerWait
    }
}
