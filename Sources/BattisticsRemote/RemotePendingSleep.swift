import Foundation

/// A phone asked the Mac to sleep, and the Mac answers before it does. Once
/// the phone has stopped waiting for that answer the request is void: a Mac
/// that comes back online hours later must not sleep because of it, nor
/// refuse other commands until then.
public struct RemotePendingSleep: Sendable, Equatable {
    public let commandID: String
    private let acceptedAt: Date

    public init(commandID: String, acceptedAt: Date = .now) {
        self.commandID = commandID
        self.acceptedAt = acceptedAt
    }

    public func isCurrent(at now: Date = .now) -> Bool {
        abs(now.timeIntervalSince(acceptedAt)) < RemoteRequest.answerWait
    }
}
