import GRDB
import os

/// The transactions that changed the database and were committed.
final class Commits: TransactionObserver, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (changed: false, count: 0))
    var count: Int { state.withLock { $0.count } }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
    func databaseDidChange(with event: DatabaseEvent) { state.withLock { $0.changed = true } }
    func databaseDidRollback(_ db: Database) { state.withLock { $0.changed = false } }
    func databaseDidCommit(_ db: Database) {
        state.withLock { state in
            if state.changed { state.count += 1 }
            state.changed = false
        }
    }
}
