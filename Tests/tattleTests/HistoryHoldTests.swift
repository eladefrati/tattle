import AppKit
import GRDB
import os
import XCTest
@testable import tattle

/// History is written every half minute, not at each reading: what readings and flow events
/// change is held until then, in the order it came, and past then while it cannot be written.
@MainActor
final class HistoryHoldTests: XCTestCase {
    /// Another connection to the database's file that holds the write lock, as another process does,
    /// from its making until `release`, or for `seconds`.
    private final class Lock: Sendable {
        private let released = DispatchSemaphore(value: 0)
        private let ended = DispatchSemaphore(value: 0)

        init(_ file: URL, for seconds: TimeInterval = 120) throws {
            let other = try DatabaseQueue(path: file.path)
            let taken = DispatchSemaphore(value: 0)
            Thread.detachNewThread { [released, ended] in
                do {
                    try other.writeWithoutTransaction { db in
                        try db.execute(sql: "BEGIN IMMEDIATE")
                        taken.signal()
                        _ = released.wait(timeout: .now() + seconds)
                        try db.execute(sql: "COMMIT")
                    }
                } catch {
                    XCTFail("the lock: \(error)")
                    taken.signal()
                }
                ended.signal()
            }
            taken.wait()
        }

        func release() {
            released.signal()
            ended.wait()
        }
    }

    /// An observer whose socket table, clock and flow events are the test's. It has made its
    /// first reading, of an empty table, so what comes next is no longer the launch.
    @MainActor
    private final class World {
        let database: AppDatabase
        let store: ConnectionStore
        let network: NetworkObserver
        private let sockets = OSAllocatedUnfairLock(initialState: [SocketEntry]())
        private let time = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        /// Whether the process table can be read; none of the connections' processes is in it.
        private let hasRecords = OSAllocatedUnfairLock(initialState: true)
        private var deliver: (@Sendable ([FlowEvent]) -> Void)?
        private var heard: UInt16 = 0
        /// A reading waits in the socket table while it is set.
        let isTableStuck = OSAllocatedUnfairLock(initialState: false)
        let readings = OSAllocatedUnfairLock(initialState: 0)

        init(_ database: AppDatabase, hold: Duration) async throws {
            self.database = database
            store = ConnectionStore(database: database)
            var deliver: (@Sendable ([FlowEvent]) -> Void)?
            network = NetworkObserver(
                store: store, rules: try RuleStore(database: database), settings: try AppSettings(store: SettingsStore(database: database)),
                socketTable: { [sockets, isTableStuck, readings] in
                    readings.withLock { $0 += 1 }
                    while isTableStuck.withLock({ $0 }) { usleep(500) }
                    return sockets.withLock { $0 }
                },
                processRecords: { [hasRecords] in hasRecords.withLock { $0 } ? ProcessTable.records(read: { [] }, report: { _ in }) : nil },
                historyHold: hold, clock: { [time] in time.withLock { $0 } },
                sniffer: { onEvents, onStatus in
                    deliver = onEvents
                    return Sniffer(open: { _ in throw CaptureError.noInterface }, host: Sniffer.Host(primaryInterface: { nil }), onEvents: onEvents, onStatus: onStatus)
                })
            network.start(every: .seconds(86400))
            self.deliver = deliver
            try await wait(for: "the first reading") { network.snapshot != nil }
        }

        var now: Date { time.withLock { $0 } }

        func wait(for what: String, _ isSo: () throws -> Bool) async throws {
            let deadline = Date().addingTimeInterval(10)
            while try !isSo(), Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
            XCTAssertTrue(try isSo(), what)
        }

        /// A reading `later` seconds after the last, with these connections open, each a port of
        /// this Mac's and a host. The ports are below the ephemeral range, with no listener, so
        /// which side connected is not known.
        func read(_ open: [(port: UInt16, host: UInt8)], later: TimeInterval = 2, hasRecords: Bool = true) async {
            time.withLock { $0 += later }
            self.hasRecords.withLock { $0 = hasRecords }
            sockets.withLock {
                $0 = open.map {
                    SocketEntry(proto: .tcp, isIPv6: false, localAddress: "192.168.1.5", localPort: $0.port, remoteAddress: "11.0.0.\($0.host)", remotePort: 443,
                                tcpState: SocketEntry.tcpEstablished, pid: 9_000_201, effectivePid: 0, uid: 501)
                }
            }
            await network.poll()
        }

        /// Hands over what the sniffer says of flows that opened just now, and waits until it is
        /// taken in: they are handled in one turn with a name for a flow of no connection.
        func hear(_ events: [(port: UInt16, host: UInt8, kind: FlowEvent.Kind)]) async throws {
            let before = network.held.outcomes
            heard += 1
            let said = events.map { FlowEvent(key: flow($0.port, $0.host), kind: $0.kind, start: now.timeIntervalSince1970) }
            let last = FlowEvent(key: flow(1000 + heard, 250), kind: .named("last.example", .sni), start: now.timeIntervalSince1970)
            try XCTUnwrap(deliver)(said + [last])
            try await wait(for: "the events are taken in") { network.held.outcomes > before }
        }

        private func flow(_ port: UInt16, _ host: UInt8) -> FlowKey {
            FlowKey(proto: .tcp, localPort: port, remote: IPAddress(bytes: [11, 0, 0, host]), remotePort: 443)
        }

        func rows() throws -> [ConnectionRecord] {
            try database.writer.read { try ConnectionRecord.order(Column("id")).fetchAll($0) }
        }

        func everyColumn() throws -> [Row] {
            try database.writer.read { try Row.fetchAll($0, sql: "SELECT * FROM connection ORDER BY id") }
        }

        /// Leaves the database no room to grow, as a full disk does, or takes that back.
        func setFull(_ full: Bool) throws {
            try database.writer.write { db in
                let pages = try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 0
                try db.execute(sql: "PRAGMA max_page_count = \(full ? pages : 1_000_000)")
            }
        }
    }

    private func world(_ database: AppDatabase? = nil, hold: Duration = .seconds(3600)) async throws -> World {
        let world = try await World(try database ?? AppDatabase.inMemory(), hold: hold)
        addTeardownBlock { @MainActor in world.network.stop() }
        return world
    }

    /// A world over a file, which another connection can hold.
    private func worldOnFile(hold: Duration = .seconds(3600)) async throws -> (World, URL) {
        let file = try file()
        return (try await world(try AppDatabase(at: file), hold: hold), file)
    }

    private func file() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "tattle-held-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appending(path: "tattle.sqlite")
    }

    /// Whatever is learned of a connection whose row is still held is on the row once it is
    /// written: written ahead of it, it would have found no row.
    func testWhatIsLearnedOfAConnectionWhoseRowIsHeldLandsOnTheRow() async throws {
        let world = try await world()
        let commits = Commits()
        world.database.writer.add(transactionObserver: commits)
        let opened = world.now + 2
        await world.read([(701, 1), (702, 2), (703, 3), (704, 4)], hasRecords: false)
        await world.read([(701, 1), (702, 2), (703, 3), (704, 4)])
        try await world.hear([(702, 2, .named("two.example", .sni)), (703, 3, .accepted), (704, 4, .named("four.example", .sni))])
        await world.read([(701, 1), (702, 2), (703, 3)])
        XCTAssertEqual(try world.rows().count, 0, "nothing is written yet")
        XCTAssertEqual(commits.count, 0)

        world.network.writeHistory()
        let rows = try world.rows()
        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(rows.map(\.localPort), [701, 702, 703, 704])
        XCTAssertEqual(rows.map(\.processName), Array(repeating: "pid 9000201", count: 4), "the owner, read at the second reading")
        XCTAssertEqual(rows.map(\.name), [nil, "two.example", nil, "four.example"])
        XCTAssertEqual(rows.map(\.direction), [.unknown, .unknown, .inbound, .unknown])
        XCTAssertEqual(rows.map(\.firstSeen), Array(repeating: opened, count: 4))
        XCTAssertEqual(rows.map(\.ended), [nil, nil, nil, opened + 4])
        XCTAssertNil(world.network.historyNotice)
    }

    /// Held and written together, the changes leave every row as they do written reading by
    /// reading: which rows, their ids and each value. A socket's port is used again for the same
    /// host, so a change made out of its order lands on another connection's row.
    func testHeldChangesLeaveTheRowsThatWritingEachReadingLeaves() async throws {
        func rows(writingEachReading: Bool) async throws -> (rows: [Row], commits: Int) {
            let world = try await world()
            let commits = Commits()
            world.database.writer.add(transactionObserver: commits)
            func done() { if writingEachReading { world.network.writeHistory() } }
            await world.read([(701, 1), (702, 2)], hasRecords: false)
            done()
            try await world.hear([(701, 1, .named("first.example", .sni)), (702, 2, .accepted)])
            done()
            await world.read([(702, 2), (703, 3)])
            done()
            // After its connection closed.
            try await world.hear([(701, 1, .named("late.example", .http))])
            done()
            await world.read([(701, 1), (702, 2), (703, 3)], later: 20)
            done()
            try await world.hear([(701, 1, .named("second.example", .quic)), (703, 3, .unnamed(.timeout))])
            done()
            await world.read([(702, 2)])
            done()
            await world.read([(701, 1), (704, 4)], later: 20)
            done()
            try await world.hear([(701, 1, .named("third.example", .sni))])
            done()
            // Past the time for a refresh, which is written at once.
            await world.read([(701, 1), (704, 4), (705, 5)], later: 301)
            done()
            await world.read([(701, 1)])
            world.network.writeHistory()
            return (try world.everyColumn(), commits.count)
        }
        let apart = try await rows(writingEachReading: true)
        let held = try await rows(writingEachReading: false)
        XCTAssertEqual(held.rows, apart.rows)
        XCTAssertEqual(held.rows.map { $0["name"] as String? }, ["late.example", nil, nil, "second.example", "third.example", nil, nil])
        XCTAssertEqual(held.rows.map { $0["ended"] as Date? != nil }, [true, true, true, true, false, true, true])
        XCTAssertGreaterThan(apart.commits, 8)
        XCTAssertEqual(held.commits, 2, "with the refresh, and at the end")
    }

    /// The time runs from the first change held, however many follow it.
    func testHistoryIsWrittenOnceItsFirstChangeHasBeenHeldLongEnough() async throws {
        let world = try await world(hold: .milliseconds(400))
        await world.read([(700, 0)])
        XCTAssertEqual(try world.rows().count, 0)
        var open: [(port: UInt16, host: UInt8)] = [(700, 0)]
        while try world.rows().isEmpty, open.count < 200 {
            try await Task.sleep(for: .milliseconds(25))
            open.append((UInt16(700 + open.count), UInt8(open.count)))
            // The clock stands still, so that no refresh writes them.
            await world.read(open, later: 0)
        }
        XCTAssertLessThan(open.count, 200, "written while connections kept coming")
        let written = try world.rows().count
        XCTAssertGreaterThan(written, 1, "with those that came since")
        try await world.wait(for: "and what came after is written in its turn") { try world.rows().count == open.count }
    }

    /// When the open connections were last seen is written every five minutes, at once and with
    /// what is held, so that a crash leaves no time older than that.
    func testOpenConnectionsAreRefreshedEveryFiveMinutes() async throws {
        let world = try await world()
        let start = world.now
        await world.read([(701, 1)])
        world.network.writeHistory()
        await world.read([(701, 1)], later: 297)
        world.network.writeHistory()
        XCTAssertEqual(try world.rows().map(\.lastSeen), [start + 2], "not refreshed within five minutes")
        await world.read([(701, 1), (702, 2)], later: 2)
        XCTAssertEqual(try world.rows().map(\.lastSeen), [start + 301, start + 301])
        await world.read([(701, 1), (702, 2)], later: 299)
        XCTAssertEqual(try world.rows().map(\.lastSeen), [start + 301, start + 301])
    }

    /// A flood is not held until its time: that would be one long write, on the main actor.
    func testManyChangesAreWrittenAheadOfTheirTime() async throws {
        let world = try await world()
        func open(_ count: Int) -> [(port: UInt16, host: UInt8)] { (0..<count).map { (UInt16(2000 + $0), UInt8($0 % 200)) } }
        await world.read(open(NetworkObserver.heldCapacity - 1))
        XCTAssertEqual(try world.rows().count, 0)
        await world.read(open(NetworkObserver.heldCapacity))
        XCTAssertEqual(try world.rows().count, NetworkObserver.heldCapacity)
    }

    /// An address is reached once a connection to it is seen, whether or not its row is written.
    func testAnAddressWhoseRowIsHeldIsNoLongerAFirstContact() async throws {
        let world = try await world()
        func isNew() -> [UInt16: Bool] {
            Dictionary((world.network.snapshot?.connections ?? []).map { ($0.connection.localPort, $0.isNew) }, uniquingKeysWith: { a, _ in a })
        }
        await world.read([(50001, 1)])
        XCTAssertEqual(isNew(), [50001: true])
        await world.read([(50001, 1), (50002, 1), (50003, 3)])
        XCTAssertEqual(isNew(), [50001: true, 50002: false, 50003: true])
        XCTAssertEqual(try world.rows().count, 0)
    }

    // MARK: Writes that fail

    /// Connections of which none is open in the rounds before and after.
    private static func burst(_ round: Int, of count: Int) -> [(port: UInt16, host: UInt8)] {
        let first = 2000 + 200 * (round % 2)
        return (0..<count).map { (port: UInt16(first + $0), host: 1) }
    }

    /// Another process that holds the database for longer than two writes wait costs nothing: what
    /// they were to make is made, in its order and with what came since, by the first that can. The
    /// line above the list is there from the first failure until then.
    func testALockThatOutlastsTwoWritesLosesNothing() async throws {
        let (world, file) = try await worldOnFile()
        let start = world.now
        await world.read([(701, 1)], hasRecords: false)
        world.network.writeHistory()
        await world.read([(701, 1), (702, 2)])
        try await world.hear([(702, 2, .named("two.example", .sni))])
        let lock = try Lock(file)
        XCTAssertNil(world.network.historyNotice)
        world.network.writeHistory()
        XCTAssertEqual(world.network.historyNotice, "Connection history is not being saved: another program is using the database")
        await world.read([(702, 2), (703, 3)])
        try await world.hear([(703, 3, .accepted)])
        world.network.writeHistory()
        await world.read([(703, 3)])
        lock.release()
        XCTAssertEqual(try world.rows().count, 1)
        XCTAssertNotNil(world.network.historyNotice)

        world.network.writeHistory()
        XCTAssertNil(world.network.historyNotice)
        let rows = try world.rows()
        XCTAssertEqual(rows.map(\.localPort), [701, 702, 703])
        XCTAssertEqual(rows.map(\.processName), Array(repeating: "pid 9000201", count: 3))
        XCTAssertEqual(rows.map(\.name), [nil, "two.example", nil])
        XCTAssertEqual(rows.map(\.direction), [.unknown, .unknown, .inbound])
        XCTAssertEqual(rows.map(\.firstSeen), [start + 2, start + 4, start + 6])
        XCTAssertEqual(rows.map(\.ended), [start + 6, start + 8, nil])
    }

    /// The next try comes by itself, with nothing new to write.
    func testAFailedWriteIsTriedAgainInItsTime() async throws {
        let (world, file) = try await worldOnFile(hold: .milliseconds(200))
        let lock = try Lock(file)
        await world.read([(701, 1)])
        try await world.wait(for: "the write fails") { world.network.historyNotice != nil }
        lock.release()
        try await world.wait(for: "the row is written") { try world.rows().count == 1 }
        XCTAssertNil(world.network.historyNotice)
    }

    /// A disk that fills while rows are held has cost nothing once there is room again, and the
    /// line above the list goes then, whether or not a connection has opened since.
    func testADiskThatFillsAndHasRoomAgainLosesNothing() async throws {
        let world = try await world()
        func open(_ count: Int) -> [(port: UInt16, host: UInt8)] { (0..<count).map { (UInt16(2000 + $0), UInt8($0 % 200)) } }
        await world.read(open(120))
        try world.setFull(true)
        world.network.writeHistory()
        XCTAssertEqual(world.network.historyNotice, "Connection history is not being saved: the disk is full")
        await world.read(open(160))
        world.network.writeHistory()
        XCTAssertNotNil(world.network.historyNotice)

        try world.setFull(false)
        world.network.writeHistory()
        XCTAssertNil(world.network.historyNotice)
        XCTAssertEqual(try world.rows().map(\.localPort), open(160).map(\.port))
    }

    /// The main actor waits a moment for another process, once for each write that falls due: not
    /// at each reading, though a refresh is due and far more is held than is written early.
    func testAnotherProcessHardlyHoldsUpTheReadings() async throws {
        let (world, file) = try await worldOnFile()
        let lock = try Lock(file)
        let began = Date()
        await world.read([(701, 1)])
        world.network.writeHistory()
        await world.read([(701, 1)], later: 301)
        for _ in 0..<20 { await world.read([(701, 1)]) }
        for round in 0..<12 { await world.read(Self.burst(round, of: 150)) }
        XCTAssertLessThan(Date().timeIntervalSince(began), 4, "34 readings and two writes, which wait 0.25 s here, and 5 s by themselves")
        lock.release()
        world.network.writeHistory()
        XCTAssertEqual(try world.rows().count, 1 + 12 * 150)
    }

    /// The pruning waits until nothing is left from a write that failed, since it goes by last-seen
    /// times that may be among it. One that fails itself is not tried at every reading after.
    func testThePruningGivesWayToAnotherProcess() async throws {
        let (world, file) = try await worldOnFile()
        func addExpired() throws {
            let old = world.now - 40 * 86400
            try world.store.open(ConnectionRecord(
                Connection(id: "old", proto: .tcp, pid: 1, uid: 501, localPort: 50000, remoteAddress: "11.0.0.9", remotePort: 443, isIPv6: false, scope: .remote,
                           tcpState: 4, firstSeen: old, lastSeen: old, ended: old, preExisting: false, direction: .outbound), processName: "x"))
        }
        try addExpired()
        await world.read([], later: 3500)
        var lock = try Lock(file)
        await world.read([], later: 110)
        lock.release()
        XCTAssertNil(world.network.historyNotice, "no write was due, only the pruning")
        await world.read([])
        XCTAssertEqual(try world.rows().count, 1)
        await world.read([], later: 3601)
        XCTAssertEqual(try world.rows().count, 0, "in its next turn")

        try addExpired()
        lock = try Lock(file)
        await world.read([], later: 3601)
        lock.release()
        XCTAssertNotNil(world.network.historyNotice)
        await world.read([])
        XCTAssertEqual(try world.rows().count, 1, "a write is still to be made")
        world.network.writeHistory()
        await world.read([])
        XCTAssertEqual(try world.rows().count, 0)
    }

    /// A close that could never be made leaves its row open. When the same socket is used again the
    /// row ends when its connection was last seen, not with the later one.
    func testAKeyUsedAgainAfterALostCloseLeavesTheEarlierRowAlone() async throws {
        let world = try await world()
        let start = world.now
        await world.read([(701, 1)])
        world.network.writeHistory()
        func refuse(_ sql: String) async throws { try await world.database.writer.write { try $0.execute(sql: sql) } }
        try await refuse("CREATE TRIGGER refused BEFORE UPDATE OF ended ON connection BEGIN SELECT RAISE(ABORT, 'refused'); END")
        await world.read([])
        world.network.writeHistory()
        try await refuse("DROP TRIGGER refused")
        await world.read([(701, 1)], later: 20)
        try await world.hear([(701, 1, .accepted)])
        world.network.writeHistory()
        await world.read([])
        world.network.writeHistory()
        let rows = try world.rows()
        XCTAssertEqual(rows.map(\.firstSeen), [start + 2, start + 24])
        XCTAssertEqual(rows.map(\.ended), [start + 2, start + 26])
        XCTAssertEqual(rows.map(\.direction), [.unknown, .inbound])
    }

    /// What is kept while it cannot be written has a bound, past which the oldest goes. A
    /// connection whose opening went with it has no row, and what else is known of it does not land
    /// on the row of an earlier one with the same key.
    func testTheOldestChangesGoWhenTooManyAreKept() async throws {
        let (world, file) = try await worldOnFile()
        let start = world.now
        await world.read([(701, 1)])
        world.network.writeHistory()
        let lock = try Lock(file)
        await world.read([])
        await world.read([(701, 1), (702, 2)])
        // Each reading but the first opens 200 and closes 200.
        let rounds = NetworkObserver.keptCapacity / 400 + 2
        for round in 0..<rounds {
            await world.read([(701, 1), (702, 2)] + Self.burst(round, of: 200), later: 0.01)
        }
        try await world.hear([(701, 1, .accepted)])
        // They go only when a write tried again fails too.
        try await Task.sleep(for: NetworkObserver.retryPause)
        world.network.writeHistory()
        await world.read([(703, 3)])
        lock.release()
        world.network.writeHistory()

        let rows = try world.rows()
        let first = try XCTUnwrap(rows.first)
        XCTAssertEqual(rows.filter { $0.localPort == 701 }.count, 1)
        XCTAssertEqual(first.ended, start + 2, "its close went too, so it ends when it was last seen")
        XCTAssertEqual(first.direction, .unknown)
        XCTAssertEqual(rows.filter { $0.localPort == 702 }.count, 0)
        XCTAssertEqual(rows.last?.localPort, 703, "the newest is kept")
        XCTAssertGreaterThan(rows.count, NetworkObserver.keptCapacity / 2 - 200)
        XCTAssertLessThan(rows.count, 1 + rounds * 200)
        XCTAssertNil(world.network.historyNotice)
    }

    /// A flood that brings more than are kept, after a write that a short lock made fail, is
    /// written before any of it is dropped, and without waiting for the next write's time.
    func testAFloodAfterAShortLockLosesNothing() async throws {
        let (world, file) = try await worldOnFile()
        let lock = try Lock(file)
        await world.read([(701, 1)])
        world.network.writeHistory()
        XCTAssertNotNil(world.network.historyNotice)
        lock.release()
        let rounds = NetworkObserver.keptCapacity / 400 + 2
        for round in 0..<rounds { await world.read(Self.burst(round, of: 200), later: 0.01) }
        try await Task.sleep(for: .seconds(1))
        await world.read([])
        XCTAssertNil(world.network.historyNotice)
        XCTAssertEqual(try world.rows().count, 1 + rounds * 200)
    }

    /// One reading can bring more than are kept. The first write of it that fails drops none.
    func testAReadingOfMoreThanAreKeptOutlivesAShortLock() async throws {
        let (world, file) = try await worldOnFile()
        // The one that is refused closes as many as it opens.
        let count = NetworkObserver.keptCapacity / 2 + 50
        await world.read((0..<count).map { (port: UInt16(2000 + $0), host: 1) })
        let lock = try Lock(file)
        await world.read((0..<count).map { (port: UInt16(2000 + $0), host: 2) })
        XCTAssertNotNil(world.network.historyNotice)
        lock.release()
        world.network.writeHistory()
        let rows = try world.rows()
        XCTAssertEqual(rows.count, 2 * count)
        XCTAssertEqual(rows.count { $0.ended != nil }, count)
    }

    /// Hours of refreshes while nothing can be written are one to write, which leaves the rows as
    /// all of them would: the open ones last seen at the last, the closed ones as they closed.
    func testOneRefreshIsHeldHoweverLongWritesFail() async throws {
        let (world, file) = try await worldOnFile()
        let start = world.now
        let open = (0..<50).map { (port: UInt16(2000 + $0), host: UInt8(1)) }
        await world.read(open)
        world.network.writeHistory()
        let commits = Commits()
        world.database.writer.add(transactionObserver: commits)
        let lock = try Lock(file)
        for _ in 0..<5 { await world.read(open, later: 301) }
        await world.read(Array(open.dropFirst()))
        // The same socket again, with a refresh held from before it closed.
        await world.read(open)
        for _ in 0..<5 { await world.read(open, later: 301) }
        lock.release()
        world.network.writeHistory()
        XCTAssertEqual(commits.updates, 1 + 50, "one close, and each open row refreshed once")
        let rows = try world.rows()
        XCTAssertEqual(rows.count, 51)
        XCTAssertEqual(rows.map(\.ended), [start + 2 + 5 * 301 + 2] + Array(repeating: nil, count: 50))
        XCTAssertEqual(rows.map(\.lastSeen), [start + 2 + 5 * 301] + Array(repeating: world.now, count: 50))
    }

    // MARK: Damage

    /// A history file of an earlier run, a row for each of 3 ports of 150 addresses, with a page
    /// overwritten with zeros: of the flow index (its leaves begin with 10) or the table (13), the
    /// one that has all of `marks`. The row of 11.0.0.150 port 703 is still open.
    private func damagedHistory(_ kind: UInt8, _ marks: [String]) throws -> AppDatabase {
        let file = try file()
        let queue = try DatabaseQueue(path: file.path)
        try AppDatabase.migrator.migrate(queue)
        let then = Date(timeIntervalSince1970: 1_799_000_000)
        try queue.write { db in
            for number in 0..<450 {
                let (host, port) = (100 + number / 3, 701 + number % 3)
                try db.execute(sql: """
                    INSERT INTO connection (key, proto, pid, uid, processName, appPath, localPort, remoteAddress, remotePort, isIPv6, scope, firstSeen, lastSeen, ended, preExisting, direction)
                    VALUES (?, 'tcp', 1, 501, 'x', ?, ?, ?, 443, 0, 'remote', ?, ?, ?, 0, 'outbound')
                    """, arguments: ["9000201:tcp/\(port)>11.0.0.\(host):443", "/x/row-\(host)-", port, "11.0.0.\(host)", then, then, host == 150 && port == 703 ? nil : then])
            }
        }
        try queue.close()
        var data = try Data(contentsOf: file)
        let pages = stride(from: 4096, to: data.count, by: 4096).filter { page in
            data[page] == kind && marks.allSatisfy { data.range(of: Data($0.utf8), in: page..<page + 4096) != nil }
        }
        XCTAssertEqual(pages.count, 1, "pages of kind \(kind) with \(marks)")
        let page = try XCTUnwrap(pages.first)
        data.replaceSubrange(page..<page + 4096, with: Data(count: 4096))
        try data.write(to: file)
        return try AppDatabase(at: file)
    }

    /// A damaged page costs the changes that need it: SQLite commits nothing of a transaction that
    /// met one, so the others are made apart from them, and none is held to meet it again.
    func testADamagedPageCostsOnlyWhatNeedsIt() async throws {
        let index = (kind: UInt8(10), marks: ["11.0.0.149", "11.0.0.150", "11.0.0.151"])
        let table = (kind: UInt8(13), marks: ["/x/row-149-", "/x/row-150-", "/x/row-151-"])
        for (place, isNamed, port, saved) in [(index, false, 702, false), (table, true, 702, true), (table, false, 703, true)] as [((kind: UInt8, marks: [String]), Bool, UInt16, Bool)] {
            let what = "kind \(place.kind), port \(port)"
            let world = try await world(try damagedHistory(place.kind, place.marks))
            // The launch cannot read a damaged table, which it says for the run.
            func isSaidUnsaved() -> Bool { world.network.historyNotice?.hasPrefix("Connection history is not being saved") == true }
            func rows() throws -> [ConnectionRecord] {
                try world.database.writer.read { try ConnectionRecord.filter(Column("id") > 450).order(Column("id")).fetchAll($0) }
            }
            await world.read([(801, 1), (port, 150), (802, 2)])
            if isNamed { try await world.hear([(801, 1, .named("one.example", .sni)), (port, 150, .named("damaged.example", .sni))]) }
            await world.read([(802, 2), (803, 3)])
            world.network.writeHistory()
            XCTAssertEqual(try rows().map(\.localPort), [801] + (saved ? [port] : []) + [802, 803], what)
            XCTAssertEqual(try rows().first?.name, isNamed ? "one.example" : nil, what)
            XCTAssertNotNil(try rows().first?.ended, what)
            XCTAssertEqual(isSaidUnsaved(), !saved, "\(what): said when a row is lost")

            let commits = Commits()
            world.database.writer.add(transactionObserver: commits)
            await world.read([(803, 3)])
            world.network.writeHistory()
            XCTAssertEqual(commits.count, 1, "\(what): what met the damage is not tried again")
            XCTAssertFalse(isSaidUnsaved(), what)
        }
    }

    /// A refresh covers every open connection, and one of them on a damaged page is left out alone.
    func testARefreshOfADamagedRowRefreshesTheOthers() throws {
        let store = ConnectionStore(database: try damagedHistory(13, ["/x/row-149-", "/x/row-150-", "/x/row-151-"]))
        func record(_ port: UInt16) -> ConnectionRecord {
            ConnectionRecord(Connection(id: "\(port)", proto: .tcp, pid: 1, uid: 501, localPort: port, remoteAddress: "11.0.0.9", remotePort: 443, isIPv6: false, scope: .remote,
                                        tcpState: 4, firstSeen: Date(timeIntervalSince1970: 1_800_000_000), lastSeen: Date(timeIntervalSince1970: 1_800_000_000), ended: nil,
                                        preExisting: false, direction: .outbound), processName: "x")
        }
        XCTAssertEqual(try store.write([.open(record(1)), .open(record(2))]).count, 0)
        let later = Date(timeIntervalSince1970: 1_800_000_300)
        let touch = ConnectionStore.Change.touch(keys: ["1", "9000201:tcp/703>11.0.0.150:443", "2"], at: later)
        XCTAssertThrowsError(try store.write([touch])) { XCTAssertTrue(AppDatabase.isDamage($0), "\($0)") }
        let result = store.writeApart([touch])
        XCTAssertEqual(result.done, 1)
        XCTAssertEqual(result.leftOut.map(\.change), [0])
        XCTAssertNil(result.failure)
        XCTAssertEqual(try store.history(remoteAddress: "11.0.0.9").map(\.lastSeen), [later, later])
    }

    /// The database may be closed once the observer has stopped, so a reading still under way then
    /// leaves nothing behind to be written.
    func testNothingIsHeldOrWrittenAfterTheEnd() async throws {
        let world = try await world()
        await world.read([(701, 1)])
        let before = world.readings.withLock { $0 }
        world.isTableStuck.withLock { $0 = true }
        let reading = Task { await world.read([(701, 1), (702, 2)], later: 301) }
        try await world.wait(for: "the reading is under way") { world.readings.withLock { $0 } > before }
        world.network.stop()
        XCTAssertEqual(try world.rows().map(\.localPort), [701])
        world.isTableStuck.withLock { $0 = false }
        await reading.value
        XCTAssertEqual(world.network.snapshot?.connections.count, 2)
        world.network.writeHistory()
        world.network.stop()
        XCTAssertEqual(try world.rows().map(\.localPort), [701])
    }

    /// A name that cannot be written leaves its row, which is saved: the log alone says so.
    func testANameThatCannotBeWrittenIsNotSaidToBeHistoryNotSaved() async throws {
        let world = try await world()
        try await world.database.writer.write {
            try $0.execute(sql: "CREATE TRIGGER refused BEFORE UPDATE OF name ON connection BEGIN SELECT RAISE(ABORT, 'refused'); END")
        }
        await world.read([(701, 1)])
        try await world.hear([(701, 1, .named("one.example", .sni))])
        world.network.writeHistory()
        XCTAssertEqual(try world.rows().map(\.name), [nil])
        XCTAssertNil(world.network.historyNotice)
    }

    // MARK: The app's own ends

    /// The app over a file, with one connection's row written and another's held.
    private func app() async throws -> (state: AppState, file: URL) {
        let file = try file()
        let sockets = OSAllocatedUnfairLock(initialState: 1)
        let state = try AppState(database: try AppDatabase(at: file), socketTable: {
            (0..<sockets.withLock { $0 }).map {
                SocketEntry(proto: .tcp, isIPv6: false, localAddress: "192.0.2.1", localPort: UInt16(50000 + $0), remoteAddress: "203.0.113.5", remotePort: 443,
                            tcpState: SocketEntry.tcpEstablished, pid: 9_000_202, effectivePid: 0, uid: 501)
            }
        })
        await state.network.poll()
        try await Task.sleep(for: .milliseconds(20))
        sockets.withLock { $0 = 2 }
        await state.network.poll()
        XCTAssertEqual(try state.connections.count(), 1, "the second connection's row is held")
        return (state, file)
    }

    /// Quitting writes what is held, and when the open connections were last seen: the next
    /// launch ends their rows there.
    func testQuittingWritesWhatIsHeld() async throws {
        let (state, file) = try await app()
        let seen = try XCTUnwrap(state.network.snapshot?.takenAt)
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        let next = ConnectionStore(database: try AppDatabase(at: file))
        try next.closeStale()
        let ended = try next.history(remoteAddress: "203.0.113.5").map { try XCTUnwrap($0.ended).timeIntervalSince(seen) }
        XCTAssertEqual(ended.count, 2)
        XCTAssertTrue(ended.allSatisfy { abs($0) < 0.002 }, "\(ended)")
        withExtendedLifetime(state) {}
    }

    /// A Mac that goes to sleep may not wake with the app still running.
    func testGoingToSleepWritesWhatIsHeld() async throws {
        let (state, _) = try await app()
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(try state.connections.count(), 2)
    }

    /// Sleep while another process holds the database keeps what is held for the next write.
    func testGoingToSleepUnderALockLosesNothing() async throws {
        let (state, file) = try await app()
        let lock = try Lock(file)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        lock.release()
        XCTAssertEqual(try state.connections.count(), 1)
        state.network.writeHistory()
        XCTAssertEqual(try state.connections.count(), 2)
    }

    /// Quitting writes what an earlier write could not, and waits longer for another process than a
    /// write that is tried again does.
    func testQuittingWritesWhatAFailedWriteLeft() async throws {
        let (state, file) = try await app()
        var lock = try Lock(file)
        state.network.writeHistory()
        XCTAssertNotNil(state.network.historyNotice)
        lock.release()
        lock = try Lock(file, for: 1.5)
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(try ConnectionStore(database: try AppDatabase(at: file)).count(), 2)
        withExtendedLifetime((state, lock)) {}
    }
}
