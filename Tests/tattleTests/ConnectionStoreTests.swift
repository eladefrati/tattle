import AppKit
import GRDB
import XCTest
@testable import tattle

final class ConnectionStoreTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private var store: ConnectionStore!

    override func setUpWithError() throws {
        store = ConnectionStore(database: try AppDatabase.inMemory())
    }

    private func connection(_ pid: Int32, _ remote: String, port: UInt16 = 443, at: Date? = nil, preExisting: Bool = false) -> Connection {
        let at = at ?? t0
        return Connection(id: "\(pid):tcp/50000>\(remote):\(port)", proto: .tcp, pid: pid, uid: 501, localPort: 50000,
                          remoteAddress: remote, remotePort: port, isIPv6: false, scope: .remote, tcpState: 4,
                          firstSeen: at, lastSeen: at, ended: nil, preExisting: preExisting, direction: .outbound)
    }

    func testKnownAddressesAreOnlyWhatThisMacWasSeenReaching() throws {
        var accepted = connection(100, "203.0.113.5", at: t0)
        accepted.direction = .inbound
        var unproven = connection(300, "203.0.113.6", at: t0)
        unproven.direction = .unknown
        try store.open(ConnectionRecord(accepted, processName: "sshd"))
        try store.open(ConnectionRecord(unproven, processName: "tool"))
        try store.open(ConnectionRecord(connection(200, "17.1.1.1"), processName: "Safari"))
        XCTAssertEqual(try store.knownAddresses(), ["17.1.1.1"])
        XCTAssertEqual(try store.history(processName: "sshd").first?.direction, .inbound)
        XCTAssertEqual(try store.history(processName: "tool").first?.direction, .unknown)
        XCTAssertEqual(try store.history(processName: "Safari").first?.direction, .outbound)

        try store.setDirection(.outbound, key: unproven.id)
        XCTAssertEqual(try store.history(processName: "tool").first?.direction, .outbound)
        XCTAssertEqual(try store.knownAddresses(), ["17.1.1.1", "203.0.113.6"])

        try store.open(ConnectionRecord(connection(400, "::ffff:203.0.113.7", at: t0), processName: "tool"))
        XCTAssertEqual(try store.knownAddresses(), ["17.1.1.1", "203.0.113.6", "203.0.113.7"], "a mapped address is the IPv4 peer")
    }

    private func historyFile() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "tattle-history-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appending(path: "tattle.sqlite")
    }

    func testAHistoryFromBeforeKeepsItsRowsAndIsWrittenAhead() throws {
        func indexes(_ db: Database) throws -> [String] {
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'connection' ORDER BY name")
        }
        let url = try historyFile()
        let rows: [Row]
        let settings: [Row]
        do {
            let queue = try DatabaseQueue(path: url.path)
            try AppDatabase.migrator.migrate(queue, upTo: "v1-schema")
            try queue.write { db in
                for (i, address) in ["17.1.1.1", "::ffff:17.1.1.1", "2001:db8::1", "17.1.1.1"].enumerated() {
                    try db.execute(sql: """
                        INSERT INTO connection (key, proto, pid, uid, processName, localPort, remoteAddress, remotePort, isIPv6, scope, firstSeen, lastSeen, ended, preExisting, name, nameSource, direction)
                        VALUES (?, ?, 1, 501, 'x', 50000, ?, 443, 0, 'remote', ?, ?, ?, 0, 'a.example', 'sni', 'outbound')
                        """, arguments: ["k\(i)", i == 2 ? "udp" : "tcp", address, t0 + Double(i), t0 + Double(i), i == 2 ? nil : t0 + 9])
                }
                try db.execute(sql: "INSERT INTO setting (key, value) VALUES ('provider.command', 'mine')")
            }
            rows = try queue.read { try Row.fetchAll($0, sql: "SELECT * FROM connection ORDER BY id") }
            settings = try queue.read { try Row.fetchAll($0, sql: "SELECT * FROM setting ORDER BY key") }
            XCTAssertEqual(try queue.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") }, "delete")
            XCTAssertEqual(try queue.read(indexes), ["connection_firstSeen", "connection_flow", "connection_open", "connection_remote"])
        }

        let database = try AppDatabase(at: url)
        try database.writer.read { db in
            XCTAssertEqual(try indexes(db), ["connection_firstSeen", "connection_flow", "connection_open"])
            XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT * FROM connection ORDER BY id"), rows)
            XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT * FROM setting ORDER BY key"), settings)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT name FROM pragma_index_info('connection_flow')"),
                           ["remoteAddress", "localPort", "remotePort", "proto"])
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA journal_mode"), "wal")
            XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA synchronous"), 1, "NORMAL: synced at checkpoints")
            XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA journal_size_limit"), AppDatabase.logSizeLimit)
        }
    }

    /// The switch to the log is not a condition for starting. When it fails, here because
    /// another process is writing the file, the run keeps the rollback journal and still writes
    /// history; the next launch switches.
    func testAFailedSwitchToTheLogLeavesTheFileOpenAndWritable() throws {
        let url = try historyFile()
        try AppDatabase.migrator.migrate(try DatabaseQueue(path: url.path))
        let other = try DatabaseQueue(path: url.path)
        let database = try other.inDatabase { db in
            try db.execute(sql: "BEGIN IMMEDIATE")
            defer { try? db.execute(sql: "ROLLBACK") }
            return try AppDatabase(at: url)
        }
        XCTAssertEqual(try database.writer.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") }, "delete")
        let history = ConnectionStore(database: database)
        try history.open(ConnectionRecord(connection(100, "17.1.1.1"), processName: "Safari"))
        XCTAssertEqual(try history.count(), 1)

        let next = try AppDatabase(at: url)
        XCTAssertEqual(try next.writer.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") }, "wal")
        XCTAssertEqual(try ConnectionStore(database: next).count(), 1)
    }

    /// Until the database is closed, its latest changes can be in the log alone. When the app
    /// quits they are folded into the file, which then holds them by itself.
    @MainActor
    func testQuittingFoldsTheLogIntoTheFile() throws {
        let url = try historyFile()
        /// The rows a copy of the file has without the log beside it.
        func rowsInTheFileAlone() throws -> Int {
            let copy = try historyFile()
            try FileManager.default.copyItem(at: url, to: copy)
            return try DatabaseQueue(path: copy.path).read { try ConnectionRecord.fetchCount($0) }
        }
        let state = try AppState(database: try AppDatabase(at: url), socketTable: { [] })
        try state.connections.open(ConnectionRecord(connection(100, "17.1.1.1"), processName: "Safari"))
        XCTAssertEqual(try rowsInTheFileAlone(), 0)

        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(try rowsInTheFileAlone(), 1)
        withExtendedLifetime(state) {}
        XCTAssertEqual(try ConnectionStore(database: AppDatabase(at: url)).count(), 1)
    }

    func testAFailureIsToldInPlainWords() {
        let words: [(ResultCode, String)] = [
            (.SQLITE_FULL, "the disk is full"), (.SQLITE_CORRUPT, "the database is damaged"), (.SQLITE_NOTADB, "the database is damaged"),
            (.SQLITE_READONLY, "the database can be read but not changed"), (.SQLITE_IOERR_WRITE, "the disk could not be read or written"),
            (.SQLITE_CANTOPEN, "the database file could not be opened"), (.SQLITE_BUSY, "another program is using the database"),
            (.SQLITE_ERROR, "the database reported \"no such table: connection\""),
        ]
        for (code, reason) in words {
            XCTAssertEqual(AppDatabase.reason(for: DatabaseError(resultCode: code, message: "no such table: connection", sql: "INSERT")), reason)
        }
    }

    func testOpenCloseAndHistory() throws {
        let a = try store.open(ConnectionRecord(connection(100, "17.1.1.1"), processName: "Safari", appName: "Safari", appPath: "/Applications/Safari.app", signer: "Apple"))
        XCTAssertNotNil(a.id)
        try store.open(ConnectionRecord(connection(200, "1.1.1.1", at: t0 + 1, preExisting: true), processName: "node"))
        try store.close(key: a.key, lastSeen: t0 + 8, ended: t0 + 10)

        let apple = try store.history(remoteAddress: "17.1.1.1")
        XCTAssertEqual(apple.count, 1)
        XCTAssertEqual(apple[0].ended, t0 + 10)
        XCTAssertEqual(apple[0].lastSeen, t0 + 8)
        XCTAssertEqual(apple[0].appName, "Safari")
        XCTAssertEqual(apple[0].proto, .tcp)
        XCTAssertEqual(apple[0].scope, .remote)
        XCTAssertNil(apple[0].name)
        XCTAssertEqual(try store.history(processName: "node").first?.preExisting, true)
        XCTAssertEqual(try store.knownAddresses(), ["17.1.1.1", "1.1.1.1"])

        // A new connection to the same peer is a new row; closing touches only the open one.
        try store.open(ConnectionRecord(connection(100, "17.1.1.1", at: t0 + 20), processName: "Safari"))
        try store.close(key: a.key, lastSeen: t0 + 30, ended: t0 + 32)
        let both = try store.history(remoteAddress: "17.1.1.1")
        XCTAssertEqual(both.map { $0.ended }, [t0 + 32, t0 + 10], "newest first")
    }

    func testNameGoesOnTheNewestRowOfTheFlowOpenOrClosed() throws {
        let flow = FlowKey(proto: .tcp, localPort: 50000, remote: IPAddress(bytes: [17, 1, 1, 1]), remotePort: 443)
        let first = try store.open(ConnectionRecord(connection(100, "17.1.1.1"), processName: "Safari"))
        try store.close(key: first.key, lastSeen: t0 + 1, ended: t0 + 2)
        try store.open(ConnectionRecord(connection(200, "17.1.1.1", at: t0 + 20), processName: "curl"))
        try store.record([(flow, .named(ConnectionName(name: "www.apple.com", source: .sni, kind: .destination)), t0 + 20)])
        let rows = try store.history(remoteAddress: "17.1.1.1")
        XCTAssertEqual(rows.map(\.name), ["www.apple.com", nil], "the reused port names the newest row only, whatever its pid")
        XCTAssertEqual(rows[0].nameSource, "sni")

        try store.close(key: rows[0].key, lastSeen: t0 + 21, ended: t0 + 22)
        try store.record([(flow, .named(ConnectionName(name: "cdn.apple.com", source: .dns, kind: .destination)), t0 + 20)])
        XCTAssertEqual(try store.history(remoteAddress: "17.1.1.1")[0].name, "cdn.apple.com", "a DNS fallback can land after the connection closed")

        var mapped = connection(300, "::ffff:17.1.1.1", at: t0 + 30)
        mapped.isIPv6 = true
        try store.open(ConnectionRecord(mapped, processName: "node"))
        try store.record([(flow, .named(ConnectionName(name: "v6.apple.com", source: .quic, kind: .destination)), t0 + 30)])
        XCTAssertEqual(try store.history(remoteAddress: "::ffff:17.1.1.1")[0].name, "v6.apple.com", "an IPv6 socket talking IPv4")
        try store.record([(FlowKey(proto: .udp, localPort: 1, remote: IPAddress(bytes: [2, 2, 2, 2]), remotePort: 443), .named(ConnectionName(name: "nowhere", source: .sni, kind: .destination)), t0)])
        XCTAssertFalse(try (store.history(remoteAddress: "17.1.1.1") + store.history(remoteAddress: "::ffff:17.1.1.1")).contains { $0.name == "nowhere" },
                       "a flow with no row names none")

        try store.record([(flow, .unnamed(.timeout), t0 + 30)])
        let silent = try store.history(remoteAddress: "::ffff:17.1.1.1")[0]
        XCTAssertNil(silent.name)
        XCTAssertEqual(silent.nameSource, "none:timeout", "why there is no name, where a source would be")
    }

    /// The sniffer often names a flow before the socket table shows it. Until the poll adds
    /// the new connection's row, the newest row for the four-tuple is an older connection's,
    /// and it must keep its own outcome; the new row takes the name when it is added.
    func testANameThatArrivesBeforeItsRowLeavesOlderRowsAlone() throws {
        let flow = FlowKey(proto: .tcp, localPort: 50000, remote: IPAddress(bytes: [17, 1, 1, 1]), remotePort: 443)
        var old = ConnectionRecord(connection(100, "17.1.1.1"), processName: "Safari")
        old.name = "old.example.com"
        old.nameSource = "sni"
        old = try store.open(old)
        try store.close(key: old.key, lastSeen: t0 + 1, ended: t0 + 2)

        try store.record([(flow, .named(ConnectionName(name: "new.example.com", source: .quic, kind: .destination)), t0 + 60)])
        let rows = try store.history(remoteAddress: "17.1.1.1")
        XCTAssertEqual(rows.map(\.name), ["old.example.com"])
        XCTAssertEqual(rows.map(\.nameSource), ["sni"])

        // A poll already under way when the flow opened records it a moment earlier.
        try store.open(ConnectionRecord(connection(200, "17.1.1.1", at: t0 + 59.5), processName: "curl"))
        try store.record([(flow, .named(ConnectionName(name: "new.example.com", source: .quic, kind: .destination)), t0 + 60)])
        XCTAssertEqual(try store.history(remoteAddress: "17.1.1.1").map(\.name), ["new.example.com", "old.example.com"])
    }

    /// The outcomes of a batch share a transaction and not their failures: one whose row
    /// cannot be read is reported, and the others are recorded.
    func testAnOutcomeThatCannotBeRecordedLeavesTheRestOfItsBatch() throws {
        let flows = (1...3).map { FlowKey(proto: .tcp, localPort: 50000, remote: IPAddress(bytes: [17, 1, 1, UInt8($0)]), remotePort: 443) }
        for flow in flows { try store.open(ConnectionRecord(connection(100, flow.remote.text), processName: "Safari")) }
        try store.database.writer.write { db in
            try db.execute(sql: "UPDATE connection SET scope = 'nowhere' WHERE remoteAddress = ?", arguments: [flows[1].remote.text])
        }
        let named = NameOutcome.named(ConnectionName(name: "www.apple.com", source: .sni, kind: .destination))
        XCTAssertThrowsError(try store.record(flows.map { ($0, named, t0) }))
        let names = try store.database.writer.read { db in
            try flows.map { try String.fetchOne(db, sql: "SELECT name FROM connection WHERE remoteAddress = ?", arguments: [$0.remote.text]) }
        }
        XCTAssertEqual(names, ["www.apple.com", nil, "www.apple.com"])
    }

    /// What a reading and the sniffer change, written in one transaction, leaves every row as
    /// the same changes do in a transaction each: which rows, their ids and each value.
    func testChangesWrittenTogetherLeaveTheRowsTheyLeaveApart() throws {
        func record(_ pid: Int32, _ remote: String, direction: Connection.Direction = .outbound) -> ConnectionRecord {
            var made = connection(pid, remote, at: t0 + Double(pid))
            made.direction = direction
            return ConnectionRecord(made, processName: "pid \(pid)", appName: "App", signer: "Apple")
        }
        let before = (1...6).map { record($0, "17.1.1.\($0)", direction: .unknown) }
        var owned = before[1]
        (owned.processName, owned.appName, owned.appPath, owned.signer, owned.appSigner) = ("tool", "Tool", "/x/Tool.app", nil, "EXAMPLE DEVELOPER")
        let flow = FlowKey(proto: .tcp, localPort: 50000, remote: IPAddress(bytes: [17, 1, 1, 3]), remotePort: 443)
        let changes: [ConnectionStore.Change] = [
            .open(record(7, "2.2.2.2")), .open(record(8, "2001:db8::1")), .setOwner(owned),
            .close(key: before[0].key, lastSeen: t0 + 20, ended: t0 + 22), .close(key: "not there", lastSeen: t0, ended: t0),
            // The same socket again: its row is closed and a new one opened.
            .close(key: before[3].key, lastSeen: t0 + 21, ended: t0 + 22), .open(record(4, "17.1.1.4")),
            .touch(keys: [before[1].key, before[2].key, before[3].key], at: t0 + 60),
            .name(.named(ConnectionName(name: "www.apple.com", source: .sni, kind: .destination)), flow: flow, openedAt: t0),
            .setDirection(.inbound, key: before[4].key), .setDirection(.outbound, key: before[5].key),
        ]
        func rows(_ write: (ConnectionStore) throws -> Void) throws -> [Row] {
            let store = ConnectionStore(database: try AppDatabase.inMemory())
            for row in before { try store.open(row) }
            try write(store)
            return try store.database.writer.read { try Row.fetchAll($0, sql: "SELECT * FROM connection ORDER BY id") }
        }
        let apart = try rows { store in for change in changes { XCTAssertEqual(try store.write([change]).count, 0) } }
        let together = try rows { store in
            XCTAssertEqual(try store.write(changes).count, 0)
        }
        XCTAssertEqual(together.count, 9)
        XCTAssertEqual(together, apart)
    }

    private func result(_ write: () throws -> [ConnectionStore.LeftOut]) -> ResultCode? {
        do { _ = try write() } catch { return (error as? DatabaseError)?.resultCode }
        return nil
    }

    /// A full disk undoes the whole write, the changes that need no more room included, so the
    /// same changes can be given again once there is room.
    func testAFullDiskLeavesEveryChangeToBeMadeAgain() throws {
        var row = connection(1, "17.1.1.1")
        row.direction = .unknown
        try store.open(ConnectionRecord(row, processName: "x"))
        func setLimit(_ pages: String) throws { try store.database.writer.write { try $0.execute(sql: "PRAGMA max_page_count = \(pages)") } }
        try setLimit("\(try store.database.writer.read { try Int.fetchOne($0, sql: "PRAGMA page_count") ?? 0 })")
        let opened = (0..<200).map { ConnectionStore.Change.open(ConnectionRecord(connection(100 + $0, "2.2.2.2"), processName: "x")) }
        let changes = [.setDirection(.inbound, key: row.id)] + opened
        XCTAssertEqual(result { try store.write(changes) }, .SQLITE_FULL)
        XCTAssertEqual(try store.history(remoteAddress: "17.1.1.1").map(\.direction), [.unknown])
        XCTAssertEqual(try store.count(), 1)

        try setLimit("1000000")
        XCTAssertEqual(try store.write(changes).count, 0)
        XCTAssertEqual(try store.history(remoteAddress: "17.1.1.1").map(\.direction), [.inbound])
        XCTAssertEqual(try store.count(), 201)
    }

    /// Whether another process holds the database when a write begins or, without the write-ahead
    /// log, reads the file as it is committed, none of the changes is made. The write waits as long
    /// as it was told, and the next one as long as any does.
    func testAWriteAnotherProcessIsInTheWayOfMakesNothing() throws {
        for isReading in [false, true] {
            let url = try historyFile()
            let database = try AppDatabase(at: url)
            if isReading { try database.writer.writeWithoutTransaction { try $0.execute(sql: "PRAGMA journal_mode = DELETE") } }
            let store = ConnectionStore(database: database)
            let changes = (0..<20).map { ConnectionStore.Change.open(ConnectionRecord(connection(100 + $0, "2.2.2.2"), processName: "x")) }
            let other = try DatabaseQueue(path: url.path)
            try other.writeWithoutTransaction { db in
                try db.execute(sql: isReading ? "BEGIN" : "BEGIN IMMEDIATE")
                _ = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM connection")
                let began = Date()
                XCTAssertEqual(result { try store.write(changes, waiting: 0.1) }, .SQLITE_BUSY)
                XCTAssertLessThan(Date().timeIntervalSince(began), 3, "not the 5 seconds a write waits by itself")
                try db.execute(sql: "COMMIT")
            }
            XCTAssertEqual(try store.count(), 0)
            XCTAssertEqual(try store.write(changes).count, 0)
            XCTAssertEqual(try store.count(), 20)
            XCTAssertEqual(try database.writer.read { try Int.fetchOne($0, sql: "PRAGMA busy_timeout") }, 5000)
        }
    }

    /// A change that fails for a reason of its own is left out, also when it takes the transaction
    /// with it, and the changes before and after it are made once.
    func testAChangeThatFailsForItsOwnReasonIsLeftOut() throws {
        for action in ["ABORT", "ROLLBACK"] {
            let store = ConnectionStore(database: try AppDatabase.inMemory())
            try store.database.writer.write {
                try $0.execute(sql: "CREATE TRIGGER refused BEFORE INSERT ON connection WHEN NEW.pid IN (2, 4) BEGIN SELECT RAISE(\(action), 'refused'); END")
            }
            let leftOut = try store.write((1...5).map { .open(ConnectionRecord(connection($0, "17.1.1.1"), processName: "x")) })
            XCTAssertEqual(leftOut.map(\.change), [1, 3], action)
            XCTAssertEqual(try store.history(remoteAddress: "17.1.1.1").map(\.pid).sorted(), [1, 3, 5], action)
        }
    }

    /// A row whose close never reached history ends when its connection was last seen, once another
    /// connection opens with its key, and none of what follows for the key lands on it.
    func testOpeningARowEndsOneLeftOpenForItsKey() throws {
        let (first, second) = (connection(1, "17.1.1.1"), connection(1, "17.1.1.1", at: t0 + 100))
        var owned = ConnectionRecord(second, processName: "later")
        owned.appName = "Later"
        XCTAssertEqual(try store.write([
            .open(ConnectionRecord(first, processName: "earlier")), .touch(keys: [first.id], at: t0 + 50),
            .open(ConnectionRecord(second, processName: "x")), .setOwner(owned), .setDirection(.inbound, key: second.id),
            .touch(keys: [second.id], at: t0 + 110), .close(key: second.id, lastSeen: t0 + 120, ended: t0 + 122),
        ]).count, 0)
        let rows = try store.database.writer.read { try ConnectionRecord.order(Column("id")).fetchAll($0) }
        XCTAssertEqual(rows.map(\.lastSeen), [t0 + 50, t0 + 120])
        XCTAssertEqual(rows.map(\.ended), [t0 + 50, t0 + 122])
        XCTAssertEqual(rows.map(\.processName), ["earlier", "later"])
        XCTAssertEqual(rows.map(\.direction), [.outbound, .inbound])
    }

    /// The query plan of the first statement containing `text` that `body` runs on a new store.
    private func plan(ofStatementContaining text: String, _ body: (ConnectionStore) throws -> Void) throws -> [String] {
        final class Statements: @unchecked Sendable { var sql: [String] = [] }
        let statements = Statements()
        let database = try AppDatabase.inMemory()
        try database.writer.writeWithoutTransaction { db in
            db.trace { event in
                if case .statement(let statement) = event { statements.sql.append(statement.expandedSQL) }
            }
        }
        try body(ConnectionStore(database: database))
        let statement = try XCTUnwrap(statements.sql.first { $0.contains(text) })
        return try database.writer.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + statement).map { $0["detail"] as String }
        }
    }

    func testNamingAFlowSearchesByTheWholeFlow() throws {
        let flow = FlowKey(proto: .tcp, localPort: 50000, remote: IPAddress(bytes: [17, 1, 1, 1]), remotePort: 443)
        let plan = try plan(ofStatementContaining: "SELECT * FROM connection") {
            try $0.record([(flow, .unnamed(.timeout), t0)])
        }
        let search = try XCTUnwrap(plan.first { $0.hasPrefix("SEARCH connection") }, "plan: \(plan)")
        for column in ["remoteAddress=?", "localPort=?", "remotePort=?", "proto=?"] {
            XCTAssertTrue(search.contains(column), "\(column) not in \(search)")
        }
    }

    func testKnownAddressesReadTheTableAndNoIndex() throws {
        let plan = try plan(ofStatementContaining: "SELECT DISTINCT remoteAddress") { _ = try $0.knownAddresses() }
        XCTAssertEqual(plan.first, "SCAN connection", "plan: \(plan)")
    }

    func testPruningSearchesByWhenARowWasFirstSeen() throws {
        let plan = try plan(ofStatementContaining: "DELETE FROM connection") { try $0.prune(endedBefore: t0) }
        XCTAssertEqual(plan, ["SEARCH connection USING INDEX connection_firstSeen (firstSeen<?)"])
    }

    /// What decides is when a connection ended, or was last seen while it is open, not when it
    /// was first seen.
    func testPruningKeepsAConnectionThatOutlivedTheCutoff() throws {
        let cutoff = t0 + 100
        for (pid, lastSeen, ended) in [(1, 99.0, 99.0), (2, 98.0, 100.0), (3, 99.0, 101.0), (4, 99.0, nil), (5, 100.0, nil)] as [(Int32, Double, Double?)] {
            var row = ConnectionRecord(connection(pid, "17.1.1.1"), processName: "x")
            row.lastSeen = t0 + lastSeen
            row.ended = ended.map { t0 + $0 }
            try store.open(row)
        }
        try store.open(ConnectionRecord(connection(6, "17.1.1.1", at: cutoff), processName: "x"))
        XCTAssertEqual(try store.prune(endedBefore: cutoff), 2)
        XCTAssertEqual(try store.history(remoteAddress: "17.1.1.1").map(\.pid).sorted(), [2, 3, 5, 6])
    }

    func testTouchStaleAndPrune() throws {
        let a = try store.open(ConnectionRecord(connection(100, "17.1.1.1"), processName: "a"))
        try store.open(ConnectionRecord(connection(200, "2.2.2.2", at: t0 + 5), processName: "b"))
        try store.touch(keys: [a.key], at: t0 + 60)
        XCTAssertEqual(try store.history(remoteAddress: "17.1.1.1")[0].lastSeen, t0 + 60)

        XCTAssertEqual(try store.closeStale(), 2, "a previous run left both open")
        XCTAssertEqual(try store.history(remoteAddress: "17.1.1.1")[0].ended, t0 + 60)
        XCTAssertEqual(try store.history(remoteAddress: "2.2.2.2")[0].ended, t0 + 5)
        XCTAssertEqual(try store.closeStale(), 0)

        XCTAssertEqual(try store.prune(endedBefore: t0 + 30), 1, "only the one that ended earlier")
        XCTAssertEqual(try store.count(), 1)
        XCTAssertEqual(try store.knownAddresses(), ["17.1.1.1"])
    }
}
