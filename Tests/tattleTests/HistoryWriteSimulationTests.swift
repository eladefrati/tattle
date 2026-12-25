import Darwin
import Foundation
import GRDB
import os
import SQLite3
import XCTest
@testable import tattle

/// What the connection history writes to disk under a day's ordinary load, in real time.
/// Connections open at random at a given rate a day and close after a few seconds, a minute or
/// half an hour, over a set that stays open throughout, and the Network observer reads them
/// every two seconds into a history that already holds a month of rows. With packets, a
/// stand-in capture also delivers each connection's SYN and ClientHello, so that each gets a
/// reading of its own as it opens, as with packet access. Once a minute, and at the end, it
/// prints the bytes the process has written since the start by the kernel's own count
/// (`ri_logical_writes`, what macOS holds against its limit on disk writes), the pages SQLite
/// wrote to the log, the transactions, and each a second or a connection. At the end every
/// connection that should have a row is looked up, and one that has none, two or another's
/// values fails the test. The observer is stopped first, which writes what it held, and a last
/// line counts that too. Runs only when `TATTLE_HISTORY_MINUTES` says for how long;
/// `TATTLE_HISTORY_PACKETS` (1) is 0 for readings by the clock alone, `TATTLE_HISTORY_PER_DAY`
/// (49,000) the connections a day, `TATTLE_HISTORY_ROWS` (1,000,000) the rows held before, and
/// `TATTLE_HISTORY_LABEL` the printed label.
final class HistoryWriteSimulationTests: XCTestCase {
    private static let me: [UInt8] = [192, 168, 1, 5]

    private struct Flow {
        let number: Int
        /// Seconds after the start.
        let opens: Double
        let closes: Double
        let remote: [UInt8]
        /// The ClientHello follows the SYN in the same read, or comes after the row is written.
        let namedLate: Bool

        var port: UInt16 { UInt16(49152 + number % 16383) }
        var address: String { remote.map(String.init).joined(separator: ".") }
        var name: String { "h\(remote[2])-\(remote[3]).example" }
    }

    /// Numbers that look random and are the same in every run (SplitMix64).
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64 = 1
        mutating func next() -> UInt64 {
            state &+= 0x9e3779b97f4a7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return z ^ (z >> 31)
        }
    }

    /// The connections of a run: `standing` open from before it until after it, then arrivals.
    private static func flows(perDay: Double, seconds: Double, standing: Int) -> [Flow] {
        var random = Seeded()
        func flow(_ number: Int, opens: Double, lasts: Double) -> Flow {
            // A few addresses take most of the connections.
            let address = Int(2000 * pow(Double.random(in: 0..<1, using: &random), 3))
            return Flow(number: number, opens: opens, closes: opens + lasts, remote: [11, 0, UInt8(address >> 8), UInt8(address & 0xff)],
                        namedLate: number % 4 == 0)
        }
        var flows = (0..<standing).map { flow($0, opens: -1, lasts: .infinity) }
        var at = 0.0
        while true {
            at -= log(1 - Double.random(in: 0..<1, using: &random)) * 86400 / perDay
            guard at < seconds else { return flows }
            let kind = Double.random(in: 0..<1, using: &random)
            let mean = kind < 0.8 ? 8.0 : kind < 0.95 ? 60 : 1800
            flows.append(flow(flows.count, opens: at, lasts: 1 - log(1 - Double.random(in: 0..<1, using: &random)) * mean))
        }
    }

    /// A raw-IP capture that hands over the packets due by the clock.
    private final class Wire: CaptureSource, @unchecked Sendable {
        let dataLinkType = PacketCapture.linkRaw
        private let packets: [(at: Double, bytes: [UInt8])]
        private let elapsed: @Sendable () -> Double
        private var sent = 0

        init(_ flows: [Flow], elapsed: @escaping @Sendable () -> Double) {
            self.elapsed = elapsed
            packets = flows.filter { $0.opens >= 0 }.flatMap { flow in
                [(flow.opens, segment(of: flow, flags: 0x02, seq: 1, payload: [])),
                 (flow.opens + (flow.namedLate ? 0.3 : 0), segment(of: flow, flags: 0x18, seq: 2, payload: hello(flow)))]
            }.enumerated().sorted { ($0.element.0, $0.offset) < ($1.element.0, $1.offset) }.map { ($0.element.0, $0.element.1) }
        }

        func install(_ filter: CaptureFilter) throws {}

        func readPackets(_ handle: (Double, [UInt8]) -> Void) throws {
            let now = elapsed()
            while sent < packets.count, packets[sent].at <= now {
                handle(Date().timeIntervalSince1970, packets[sent].bytes)
                sent += 1
            }
            usleep(10_000)
        }
    }

    private static func hello(_ flow: Flow) -> [UInt8] {
        let hello = SnifferParserTests.clientHello(sni: Array(flow.name.utf8))
        return [0x16, 0x03, 0x01, UInt8(hello.count >> 8), UInt8(hello.count & 0xff)] + hello
    }

    private static func segment(of flow: Flow, flags: UInt8, seq: UInt32, payload: [UInt8]) -> [UInt8] {
        let total = 40 + payload.count
        return [0x45, 0, UInt8(total >> 8), UInt8(total & 0xff), 0, 0, 0, 0, 64, 6, 0, 0] + me + flow.remote
            + [UInt8(flow.port >> 8), UInt8(flow.port & 0xff), 0x01, 0xbb, 0, 0, 0, UInt8(seq), 0, 0, 0, 0, 0x50, flags, 0xff, 0xff, 0, 0, 0, 0]
            + payload
    }

    private static func socket(of flow: Flow) -> SocketEntry {
        SocketEntry(proto: .tcp, isIPv6: false, localAddress: me.map(String.init).joined(separator: "."), localPort: flow.port,
                    remoteAddress: flow.address, remotePort: 443, tcpState: SocketEntry.tcpEstablished, pid: getpid(), effectivePid: 0, uid: getuid())
    }

    /// The bytes this process has written, by the kernel's count.
    private static func written() -> UInt64 {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return status == 0 ? info.ri_logical_writes : 0
    }

    /// Fills a new file with `rows` closed connections of the last 29 days, in one transaction.
    private static func fill(_ url: URL, rows: Int) throws {
        var configuration = Configuration()
        configuration.prepareDatabase { try $0.execute(sql: "PRAGMA cache_size = -1000000") }
        let queue = try DatabaseQueue(path: url.path, configuration: configuration)
        try AppDatabase.migrator.migrate(queue)
        guard rows > 0 else { return }
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO connection (key, proto, pid, uid, processName, appName, appPath, signer, appSigner, localPort, remoteAddress, remotePort,
                                        isIPv6, scope, firstSeen, lastSeen, ended, preExisting, name, nameSource, direction)
                WITH RECURSIVE n(i, port, a, b) AS (
                    SELECT 0, 50000, 1, 1
                    UNION ALL SELECT i + 1, 49152 + abs(random()) % 16383, abs(random()) % 8, abs(random()) % 256 FROM n WHERE i + 1 < :rows)
                SELECT '900:tcp/' || port || '>11.0.' || a || '.' || b || ':443', 'tcp', 900, 501, 'Example Helper', 'Example', '/Applications/Example.app',
                       'EXAMPLE DEVELOPER', 'EXAMPLE DEVELOPER', port, '11.0.' || a || '.' || b, 443, 0, 'remote',
                       strftime('%Y-%m-%d %H:%M:%f', 'now', '-' || ((:rows - i) * 2505600.0 / :rows + 20) || ' seconds'),
                       strftime('%Y-%m-%d %H:%M:%f', 'now', '-' || ((:rows - i) * 2505600.0 / :rows + 12) || ' seconds'),
                       strftime('%Y-%m-%d %H:%M:%f', 'now', '-' || ((:rows - i) * 2505600.0 / :rows + 10) || ' seconds'),
                       0, 'h' || a || '-' || b || '.example', 'sni', 'outbound'
                FROM n
                """, arguments: ["rows": rows])
        }
        try queue.close()
    }

    @MainActor
    func testWhatADaysConnectionsWrite() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let minutes = Double(environment["TATTLE_HISTORY_MINUTES"] ?? "") else {
            throw XCTSkip("set TATTLE_HISTORY_MINUTES to how long to run")
        }
        let packets = environment["TATTLE_HISTORY_PACKETS"] != "0"
        let perDay = Double(environment["TATTLE_HISTORY_PER_DAY"] ?? "") ?? 49_000
        let before = Int(environment["TATTLE_HISTORY_ROWS"] ?? "") ?? 1_000_000
        let label = "\(environment["TATTLE_HISTORY_LABEL"] ?? "this build"), \(packets ? "a reading per connection" : "readings by the clock")"

        let folder = FileManager.default.temporaryDirectory.appending(path: "tattle-writes-\(getpid())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "tattle.sqlite")
        try Self.fill(url, rows: before)
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
        print(String(format: "WRITES %@ %@: %d rows before, %.0f MB", Date().formatted(.iso8601), label, before, Double(size) / 1_048_576))

        let database = try AppDatabase(at: url)
        let seconds = minutes * 60
        let flows = Self.flows(perDay: perDay, seconds: seconds, standing: 60)
        // Set once the first reading, of the standing connections, is done and written.
        let start = OSAllocatedUnfairLock<Date?>(initialState: nil)
        let elapsed: @Sendable () -> Double = { start.withLock { $0.map { Date().timeIntervalSince($0) } } ?? -0.5 }
        let readings = OSAllocatedUnfairLock(initialState: 0)
        let me = IPAddress(bytes: Self.me)
        let store = ConnectionStore(database: database)
        let observer = NetworkObserver(
            store: store, rules: try RuleStore(database: database), settings: try AppSettings(store: SettingsStore(database: database)),
            socketTable: {
                readings.withLock { $0 += 1 }
                let now = elapsed()
                return flows.filter { $0.opens <= now && now < $0.closes }.map(Self.socket(of:))
            },
            sniffer: { onEvents, onStatus in
                Sniffer(open: { _ in
                            guard packets else { throw CaptureError.open(errno: EACCES) }
                            return Wire(flows, elapsed: elapsed)
                        },
                        host: Sniffer.Host(primaryInterface: { "en0" }, hardwareAddress: { _ in nil }, addresses: { _ in [me] }, resolvers: { [] }),
                        onEvents: onEvents, onStatus: onStatus)
            })
        observer.start()
        defer { observer.stop() }
        await observer.poll()

        func logPages() throws -> Int {
            try database.writer.read { db in
                var (now, high): (Int32, Int32) = (0, 0)
                sqlite3_db_status(db.sqliteConnection, SQLITE_DBSTATUS_CACHE_WRITE, &now, &high, 0)
                return Int(now)
            }
        }
        let commits = Commits()
        database.writer.add(transactionObserver: commits)
        let (bytesBefore, pagesBefore, readingsBefore) = (Self.written(), try logPages(), readings.withLock { $0 })
        let began = Date()
        start.withLock { $0 = began }

        func line(_ phase: String) throws {
            let time = Date().timeIntervalSince(began)
            let bytes = Double(Self.written() - bytesBefore) / 1024
            let opened = flows.count { $0.opens >= 0 && $0.opens <= time }
            print(String(format: "WRITES %@ %@ %@ %.0f of %.0f s: %.2f MB, %.2f KB/s, %.1f KB a connection, %d connections, %d readings, %d transactions, %d log pages, %d open",
                         Date().formatted(.iso8601), label, phase, time, seconds, bytes / 1024, bytes / time, bytes / Double(max(opened, 1)), opened,
                         readings.withLock { $0 } - readingsBefore, commits.count, try logPages() - pagesBefore, observer.snapshot?.connections.count ?? 0))
            fflush(stdout)
        }
        while Date().timeIntervalSince(began) < seconds {
            try await Task.sleep(for: .seconds(min(60, max(0.1, seconds - Date().timeIntervalSince(began)))))
            try line("at")
        }
        let ended = Date().timeIntervalSince(began) - 5
        observer.stop()
        try line("stopped at")
        XCTAssertNil(observer.historyNotice)

        // A connection is owed a row once a reading has come while it was open: with packets,
        // at once; by the clock, when it stayed open past two readings.
        let rows = try await database.writer.read { try ConnectionRecord.filter(Column("id") > before).fetchAll($0) }
        let byKey = Dictionary(grouping: rows, by: \.key)
        var (owed, missing, different) = (0, 0, 0)
        for flow in flows where flow.opens < ended && (packets || flow.closes - flow.opens > 5) {
            owed += 1
            guard let found = byKey[Connection.key(Self.socket(of: flow))], found.count == 1, let row = found.first else {
                missing += 1
                continue
            }
            let isClosed = flow.closes < ended
            let isAsMade = abs(row.firstSeen.timeIntervalSince(began) - max(flow.opens, 0)) < 5 && (row.ended != nil) == isClosed
                && (!isClosed || abs(row.ended!.timeIntervalSince(began) - flow.closes) < 5)
                && row.direction == .outbound && (!packets || flow.opens < 0 || row.name == flow.name)
            // One that closes while the run ends may be either.
            if !isAsMade, isClosed || flow.closes > ended + 10 { different += 1 }
        }
        print("WRITES \(label): \(owed) connections owed a row, \(missing) without exactly one, \(different) whose row says otherwise; \(rows.count) rows written")
        XCTAssertEqual(missing, 0)
        XCTAssertEqual(different, 0)
    }

    /// How long one write of a given number of changes takes, into a history of
    /// `TATTLE_HISTORY_ROWS`: what the most changes the observer holds is judged by. The changes
    /// are those of connections that open, get a name, for every other one a direction, and
    /// close. Each size is written 20 times. It judges no time: they depend on the machine and its
    /// load. Runs only when `TATTLE_HISTORY_WRITES` lists the sizes, as `64,512`.
    func testHowLongAWriteTakes() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let sizes = environment["TATTLE_HISTORY_WRITES"]?.split(separator: ",").compactMap({ Int($0) }), !sizes.isEmpty else {
            throw XCTSkip("set TATTLE_HISTORY_WRITES to the numbers of changes to write")
        }
        let before = Int(environment["TATTLE_HISTORY_ROWS"] ?? "") ?? 1_000_000
        let folder = FileManager.default.temporaryDirectory.appending(path: "tattle-writes-\(getpid())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "tattle.sqlite")
        try Self.fill(url, rows: before)
        let database = try AppDatabase(at: url)
        let store = ConnectionStore(database: database)

        var random = Seeded()
        var made = 0
        func changes(_ count: Int) -> [ConnectionStore.Change] {
            var changes: [ConnectionStore.Change] = []
            while changes.count < count {
                made += 1
                let now = Date()
                let flow = Flow(number: made, opens: 0, closes: 0, remote: [11, 0, UInt8.random(in: 0..<8, using: &random), UInt8.random(in: 0...255, using: &random)], namedLate: false)
                var tracker = ConnectionTracker()
                guard let connection = tracker.update(entries: [Self.socket(of: flow)], at: now).opened.first else { return changes }
                changes.append(.open(ConnectionRecord(connection, processName: "Example Helper", appName: "Example", appPath: "/Applications/Example.app", signer: "EXAMPLE DEVELOPER", appSigner: "EXAMPLE DEVELOPER")))
                changes.append(.name(.named(ConnectionName(name: flow.name, source: .sni, kind: .destination)),
                                     flow: FlowKey(proto: .tcp, localPort: flow.port, remote: IPAddress(bytes: flow.remote), remotePort: 443), openedAt: now))
                if made % 2 == 0 { changes.append(.setDirection(.outbound, key: connection.id)) }
                changes.append(.close(key: connection.id, lastSeen: now, ended: now))
            }
            return Array(changes.prefix(count))
        }
        func time(_ changes: [ConnectionStore.Change]) throws -> Double {
            let began = Date()
            XCTAssertEqual(try store.write(changes).count, 0)
            return Date().timeIntervalSince(began)
        }
        for size in sizes {
            let times = try (0..<20).map { _ in try time(changes(size)) }.sorted()
            print(String(format: "WRITES %@ %d changes into %d rows: %.1f ms, the slowest of 20 %.1f",
                         Date().formatted(.iso8601), size, before, times[10] * 1000, times[19] * 1000))
            fflush(stdout)
        }
    }
}
