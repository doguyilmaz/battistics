import Foundation
import Testing
@testable import BattisticsCore

struct LidSleepRollbackTests {
    @Test func keepsTryingUntilSleepIsOnAgain() {
        var isDisabled = true, failures = 9, writes = 0
        var rollback = LidSleepRollback()
        var waits: [TimeInterval] = []
        while let wait = rollback.attempt(sessionActive: false, read: { isDisabled }, write: { value in
            writes += 1
            guard writes > failures else { throw CocoaError(.fileWriteUnknown) }
            isDisabled = value
        }) { waits.append(wait) }
        #expect(!isDisabled)
        #expect(waits == [5, 10, 20, 40, 80, 160, 320, 600, 600])
        failures = 0
        #expect(rollback.attempt(sessionActive: false, read: { isDisabled }, write: { _ in writes += 1 }) == nil)
        #expect(writes == 10, "Sleep that is already on is left alone")
    }

    @Test func waitsForANewerSessionToEnd() {
        var isDisabled = true
        var rollback = LidSleepRollback()
        #expect(rollback.attempt(sessionActive: true, read: { isDisabled }, write: { isDisabled = $0 }) != nil)
        #expect(isDisabled)
        #expect(rollback.attempt(sessionActive: false, read: { isDisabled }, write: { isDisabled = $0 }) == nil)
        #expect(!isDisabled)
    }

    @Test func aWriteThatDoesNotTakeIsTriedAgain() {
        var rollback = LidSleepRollback()
        #expect(rollback.attempt(sessionActive: false, read: { true }, write: { _ in }) == 5)
        #expect(rollback.attempt(sessionActive: false, read: { throw CocoaError(.fileReadUnknown) }, write: { _ in }) == 10)
    }
}
