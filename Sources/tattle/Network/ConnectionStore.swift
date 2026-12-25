import Foundation
import GRDB

/// One connection in history: the tracker's connection plus who made it, as known when
/// it opened. The name arrives from the sniffer later, if at all.
struct ConnectionRecord: Codable, Equatable, Identifiable, Sendable {
    var id: Int64?
    var key: String
    var proto: SocketEntry.Proto
    var pid: Int32
    var uid: UInt32
    var processName: String
    var appName: String?
    var appPath: String?
    /// Who signed the process.
    var signer: String?
    /// Who signed the app it is filed under.
    var appSigner: String?
    var localPort: UInt16
    var remoteAddress: String
    var remotePort: UInt16
    var isIPv6: Bool
    var scope: Connection.Scope
    var firstSeen: Date
    var lastSeen: Date
    var ended: Date?
    var preExisting: Bool
    var direction: Connection.Direction
    var name: String?
    var nameSource: String?

    init(_ connection: Connection, processName: String, appName: String? = nil, appPath: String? = nil, signer: String? = nil, appSigner: String? = nil) {
        key = connection.id
        proto = connection.proto
        pid = connection.pid
        uid = connection.uid
        self.processName = processName
        self.appName = appName
        self.appPath = appPath
        self.signer = signer
        self.appSigner = appSigner
        localPort = connection.localPort
        remoteAddress = connection.remoteAddress
        remotePort = connection.remotePort
        isIPv6 = connection.isIPv6
        scope = connection.scope
        firstSeen = connection.firstSeen
        lastSeen = connection.lastSeen
        ended = connection.ended
        preExisting = connection.preExisting
        direction = connection.direction
    }
}

extension ConnectionRecord {
    init(_ live: LiveConnection) {
        self.init(live.connection, processName: live.owner.processName, appName: live.owner.app?.name, appPath: live.owner.app?.path,
                  signer: live.owner.signature?.summary, appSigner: live.owner.appSignature?.summary)
        name = live.name?.name
        nameSource = live.name?.source.rawValue ?? live.unnamedReason?.code
    }
}

extension SocketEntry.Proto: Codable {}
extension Connection.Scope: Codable {}

extension ConnectionRecord: FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "connection"

    mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

/// Connection history: what talked to what, kept for the retention period. A write made for one
/// connection takes its statements from the database's cache, since compiling their SQL can
/// take as long as running them.
struct ConnectionStore: Sendable {
    let database: AppDatabase

    /// One change to the history of the connections being watched.
    enum Change: Sendable {
        /// Adds a row. One still open for the same key is an earlier connection's whose close never
        /// reached history: it ends first, when it was last seen, so that what follows for the key
        /// lands on the new row alone.
        case open(ConnectionRecord)
        /// Ends the rows still open for these keys as `open` does, for connections whose own rows
        /// are not to be added.
        case endEarlier(keys: [String])
        /// Puts on the open row for the record's key its owner, read after the connection opened.
        case setOwner(ConnectionRecord)
        /// Marks the open row for `key` ended. The connection may have ended any time since
        /// it was last seen, so `ended` is the poll that noticed, and `lastSeen` the one before.
        case close(key: String, lastSeen: Date, ended: Date)
        /// Puts on the open row for `key` the direction a packet settled after the row was
        /// written: this Mac reaching out, once its opening is seen, or a peer connecting in,
        /// once this Mac's answer is.
        case setDirection(Connection.Direction, key: String)
        /// Records the sniffer's outcome for a flow (`record`).
        case name(NameOutcome, flow: FlowKey, openedAt: Date)
        /// Refreshes last-seen for connections still open, so a long one keeps its duration
        /// if the app stops uncleanly.
        case touch(keys: [String], at: Date)
    }

    /// A change `write` left out, by its place in what it was given, and why.
    typealias LeftOut = (change: Int, error: Error)

    /// Makes the changes in order, in one transaction: each transaction writes to the log the
    /// whole of every page it changed, so changes to the same pages write less together than
    /// apart. A change that fails for a reason of its own is left out and the rest are made; one
    /// that undoes the transaction as it fails has the rest made in another. Throws when the
    /// database fails (`AppDatabase.isOfTheDatabase`), when a change meets damage, for which there is
    /// `writeApart`, or when the transaction cannot begin or be committed: none of the changes is
    /// made then, and the same ones can be given again. Waits `seconds` for another process that
    /// holds the database. Returns what was left out, in order.
    func write(_ changes: [Change], waiting seconds: TimeInterval = AppDatabase.busyTimeout) throws -> [LeftOut] {
        guard !changes.isEmpty else { return [] }
        var leftOut: [Int: Error] = [:]
        while true {
            var isUndone = false
            do {
                try database.write(waiting: seconds) { db in
                    for (index, change) in changes.enumerated() where leftOut[index] == nil {
                        do {
                            try Self.make(change, in: db)
                        } catch where !AppDatabase.isOfTheDatabase(error) && !AppDatabase.isDamage(error) {
                            leftOut[index] = error
                            isUndone = !db.isInsideTransaction
                            if isUndone { throw error }
                        }
                    }
                }
                return leftOut.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
            } catch where isUndone {}
        }
    }

    /// Makes each change in a transaction of its own, in order, so that a damaged page costs those
    /// that need it and no other. Stops when the database fails. Returns how many changes, from the
    /// first, need not be given again, what of these was left out, and the failure that stopped it.
    func writeApart(_ changes: [Change], waiting seconds: TimeInterval = AppDatabase.busyTimeout) -> (done: Int, leftOut: [LeftOut], failure: Error?) {
        var leftOut: [LeftOut] = []
        for (index, change) in changes.enumerated() {
            do {
                if let error = try makeApart(change, waiting: seconds) { leftOut.append((index, error)) }
            } catch {
                return (index, leftOut, error)
            }
        }
        return (changes.count, leftOut, nil)
    }

    /// Makes one change, each of its rows by itself, and returns why it, or one of them, was left out.
    /// Made again, after a failure of the database midway, it leaves the same rows.
    private func makeApart(_ change: Change, waiting seconds: TimeInterval) throws -> Error? {
        switch change {
        case .touch(let keys, let date) where keys.count > 1:
            return try keys.reduce(nil) { try makeApart(.touch(keys: [$1], at: date), waiting: seconds) ?? $0 }
        case .endEarlier(let keys) where keys.count > 1:
            return try keys.reduce(nil) { try makeApart(.endEarlier(keys: [$1]), waiting: seconds) ?? $0 }
        default:
            break
        }
        do {
            return try write([change], waiting: seconds).first?.error
        } catch where !AppDatabase.isOfTheDatabase(error) {
            // The damage may be to the earlier row it was to end, not to where its own goes.
            guard case .open(var record) = change, AppDatabase.isDamage(error) else { return error }
            do {
                try database.write(waiting: seconds) { try record.insert($0) }
                return nil
            } catch where !AppDatabase.isOfTheDatabase(error) {
                return error
            }
        }
    }

    private static func make(_ change: Change, in db: Database) throws {
        switch change {
        case .open(var record):
            // A row that cannot be ended does not keep the new one from being added.
            do {
                try endEarlier(record.key, in: db)
            } catch where !AppDatabase.isOfTheDatabase(error) && !AppDatabase.isDamage(error) && db.isInsideTransaction {}
            try record.insert(db)
        case .endEarlier(let keys):
            for key in keys { try endEarlier(key, in: db) }
        case .setOwner(let record):
            try db.cachedStatement(sql: "UPDATE connection SET processName = ?, appName = ?, appPath = ?, signer = ?, appSigner = ? WHERE key = ? AND ended IS NULL")
                .execute(arguments: [record.processName, record.appName, record.appPath, record.signer, record.appSigner, record.key])
        case .close(let key, let lastSeen, let ended):
            try db.cachedStatement(sql: "UPDATE connection SET lastSeen = ?, ended = ? WHERE key = ? AND ended IS NULL")
                .execute(arguments: [lastSeen, ended, key])
        case .setDirection(let direction, let key):
            try db.cachedStatement(sql: "UPDATE connection SET direction = ? WHERE key = ? AND ended IS NULL")
                .execute(arguments: [direction.rawValue, key])
        case .name(let outcome, let flow, let openedAt):
            try record(outcome, flow: flow, openedAt: openedAt, in: db)
        case .touch(let keys, let date):
            let statement = try db.cachedStatement(sql: "UPDATE connection SET lastSeen = ? WHERE key = ? AND ended IS NULL")
            for key in keys { try statement.execute(arguments: [date, key]) }
        }
    }

    private static func endEarlier(_ key: String, in db: Database) throws {
        try db.cachedStatement(sql: "UPDATE connection SET ended = lastSeen WHERE key = ? AND ended IS NULL").execute(arguments: [key])
    }

    /// A poll already under way when a flow opened can record its connection this much
    /// earlier than the open; an older connection on the same four-tuple ended long before.
    static let openedSlack: TimeInterval = 3

    /// Whether a connection, live row or history row, is the one a flow that opened at
    /// `openedAt` belongs to. One first seen earlier is an older connection on the same
    /// four-tuple that the socket table has not yet shown closed. The exception is a UDP
    /// socket still open. A second QUIC connection on a kept port is the same socket table
    /// entry, so its outcome renames the row.
    static func isConnection(of flow: FlowKey, firstSeen: Date, isOpen: Bool, openedAt: Date) -> Bool {
        isConnection(isUDP: flow.proto == .udp, firstSeen: firstSeen, isOpen: isOpen, openedAt: openedAt)
    }

    static func isConnection(isUDP: Bool, firstSeen: Date, isOpen: Bool, openedAt: Date) -> Bool {
        firstSeen >= openedAt.addingTimeInterval(-openedSlack) || (isUDP && isOpen)
    }

    /// Records the sniffer's outcome on the newest row of its flow, open or not: a short
    /// connection may have closed by the time its name arrives. Only a row `isConnection`
    /// accepts is the flow's: an outcome that arrives before the poll adds the row waits in
    /// PendingNames instead of landing on an older connection's row. An unnamed outcome keeps
    /// its reason in the name source column, prefixed so it is never read as a source. An IPv6
    /// socket talking IPv4 recorded a mapped address; the flow carries the plain one.
    private static func record(_ outcome: NameOutcome, flow: FlowKey, openedAt: Date, in db: Database) throws {
        let name: String?
        let source: String
        switch outcome {
        case .named(let found):
            name = found.name
            source = found.source.rawValue
        case .unnamed(let reason):
            name = nil
            source = reason.code
        }
        let rows = try ConnectionRecord.fetchAll(
            db.cachedStatement(sql: """
                SELECT * FROM connection
                WHERE proto = ? AND localPort = ? AND remotePort = ?
                  AND (remoteAddress = ? OR remoteAddress = '::ffff:' || ?)
                ORDER BY id DESC
                """),
            arguments: [flow.proto == .tcp ? "tcp" : "udp", flow.localPort, flow.remotePort, flow.remote.text, flow.remote.text])
        guard let id = rows.first(where: {
            isConnection(of: flow, firstSeen: $0.firstSeen, isOpen: $0.ended == nil, openedAt: openedAt)
        })?.id else { return }
        try db.cachedStatement(sql: "UPDATE connection SET name = ?, nameSource = ? WHERE id = ?")
            .execute(arguments: [name, source, id])
    }

    /// Rows left open by a previous run end at their last-seen time. Called at startup
    /// before the first poll. Returns how many.
    @discardableResult
    func closeStale() throws -> Int {
        try database.writer.write { db in
            try db.execute(sql: "UPDATE connection SET ended = lastSeen WHERE ended IS NULL")
            return db.changesCount
        }
    }

    /// Deletes the rows of connections that ended, or were last seen while still open, before
    /// `cutoff`, waiting `seconds` for another process that holds the database. Returns how many. No index serves that condition, so `firstSeen` bounds the
    /// search: a connection is first seen no later than it ends, unless the clock was set back
    /// while it was open, and its row then goes once `firstSeen` has passed the cutoff too.
    @discardableResult
    func prune(endedBefore cutoff: Date, waiting seconds: TimeInterval = AppDatabase.busyTimeout) throws -> Int {
        try database.write(waiting: seconds) { db in
            try db.execute(sql: "DELETE FROM connection WHERE firstSeen < ? AND COALESCE(ended, lastSeen) < ?", arguments: [cutoff, cutoff])
            return db.changesCount
        }
    }

    /// Every address this Mac has reached: what "first contact" is measured against. An index
    /// on the address would give them in order but not the direction, so each row would be read
    /// through it, out of order; reading the table itself is faster.
    func knownAddresses() throws -> Set<String> {
        try database.writer.read { db in
            Set(try String.fetchAll(db, sql: "SELECT DISTINCT remoteAddress FROM connection NOT INDEXED WHERE direction = 'outbound'").map(Connection.wireAddress))
        }
    }

    /// Connections to one address, newest first.
    func history(remoteAddress: String, limit: Int = 200) throws -> [ConnectionRecord] {
        try database.writer.read { db in
            try ConnectionRecord
                .filter(Column("remoteAddress") == remoteAddress)
                .order(Column("firstSeen").desc)
                .limit(limit)
                .fetchAll(db)
        }
    }

    /// Connections by one process name, newest first.
    func history(processName: String, limit: Int = 200) throws -> [ConnectionRecord] {
        try database.writer.read { db in
            try ConnectionRecord
                .filter(Column("processName") == processName)
                .order(Column("firstSeen").desc)
                .limit(limit)
                .fetchAll(db)
        }
    }

    func count() throws -> Int {
        try database.writer.read { db in try ConnectionRecord.fetchCount(db) }
    }
}
