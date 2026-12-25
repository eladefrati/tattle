import Foundation
import GRDB
@testable import tattle

/// One change at a time, for tests that set up a history or look at one change's effect. The
/// first failure is thrown.
extension ConnectionStore {
    private func writeOrThrow(_ changes: [Change]) throws {
        if let leftOut = try write(changes).first { throw leftOut.error }
    }

    /// Returns the row as written, with its id.
    @discardableResult
    func open(_ record: ConnectionRecord) throws -> ConnectionRecord {
        try writeOrThrow([.open(record)])
        var record = record
        record.id = try database.writer.read { try Int64.fetchOne($0, sql: "SELECT MAX(id) FROM connection") }
        return record
    }

    func close(key: String, lastSeen: Date, ended: Date) throws { try writeOrThrow([.close(key: key, lastSeen: lastSeen, ended: ended)]) }

    func setDirection(_ direction: Connection.Direction, key: String) throws { try writeOrThrow([.setDirection(direction, key: key)]) }

    func touch(keys: [String], at date: Date) throws { try writeOrThrow([.touch(keys: keys, at: date)]) }

    func record(_ outcomes: [(flow: FlowKey, outcome: NameOutcome, openedAt: Date)]) throws {
        try writeOrThrow(outcomes.map { .name($0.outcome, flow: $0.flow, openedAt: $0.openedAt) })
    }
}
