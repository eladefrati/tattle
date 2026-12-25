import Foundation
import GRDB

/// The app's SQLite database under Application Support: one file and the write-ahead log
/// and its index beside it (`-wal`, `-shm`), opened through GRDB with versioned migrations.
/// Tests open an in-memory instance.
struct AppDatabase: Sendable {
    let writer: any DatabaseWriter

    init(at url: URL) throws {
        // A previous instance may still be exiting with the file open; wait rather than
        // fail the write at once.
        var configuration = Configuration()
        configuration.busyMode = .timeout(Self.busyTimeout)
        let queue = try DatabaseQueue(path: url.path, configuration: configuration)
        try Self.migrator.migrate(queue)
        Self.writeAhead(queue)
        writer = queue
    }

    /// How many seconds a write waits for another process that holds the database.
    static let busyTimeout: TimeInterval = 5

    /// Makes `updates` in one transaction, which waits `seconds` for another process that holds
    /// the database in place of `busyTimeout`.
    func write<T>(waiting seconds: TimeInterval, _ updates: (Database) throws -> T) throws -> T {
        try writer.writeWithoutTransaction { db in
            func wait(_ seconds: TimeInterval) throws { try db.execute(sql: "PRAGMA busy_timeout = \(Int(seconds * 1000))") }
            try wait(seconds)
            defer { try? wait(Self.busyTimeout) }
            var result: T?
            try db.inTransaction(.immediate) {
                result = try updates(db)
                return .commit
            }
            return result!
        }
    }

    /// The size the log is cut back to once a checkpoint has folded it into the file, so a
    /// large transaction (the flow index's build, a big prune) does not leave it that large.
    static let logSizeLimit = 32768

    /// History is written every half minute, what changed in it since in one transaction. A
    /// rollback journal wrote over 100 KB, synced, for one row; the write-ahead log appends the
    /// pages that changed and syncs at checkpoints. Synchronous NORMAL syncs nothing between
    /// checkpoints, so a power cut or kernel panic loses whatever was written since the last
    /// checkpoint and not yet written back by the OS; it does not corrupt the file. The switch is
    /// not a condition for starting: where it fails (another process writing the file, a full or
    /// read-only disk) the run keeps the rollback journal, and a later launch switches.
    private static func writeAhead(_ queue: DatabaseQueue) {
        do {
            try queue.writeWithoutTransaction { db in
                let mode = try String.fetchOne(db, sql: "PRAGMA journal_mode = WAL")
                guard mode == "wal" else {
                    throw DatabaseError(message: "the journal mode stayed \(mode ?? "unknown")")
                }
                try db.execute(sql: "PRAGMA synchronous = NORMAL")
                try db.execute(sql: "PRAGMA journal_size_limit = \(logSizeLimit)")
            }
        } catch {
            Log.app.error("history keeps the rollback journal this run: switching to the write-ahead log failed: \(error, privacy: .public)")
        }
    }

    /// Why a read or a write failed, in plain words that can follow a colon. A failure with no
    /// words of its own here is told in SQLite's.
    static func reason(for error: Error) -> String {
        guard let error = error as? DatabaseError else { return String(describing: error) }
        return switch error.resultCode {
        case .SQLITE_FULL: "the disk is full"
        case .SQLITE_CORRUPT, .SQLITE_NOTADB: "the database is damaged"
        case .SQLITE_READONLY: "the database can be read but not changed"
        case .SQLITE_IOERR: "the disk could not be read or written"
        case .SQLITE_CANTOPEN: "the database file could not be opened"
        case .SQLITE_BUSY, .SQLITE_LOCKED: "another program is using the database"
        default: "the database reported \"\(error.message ?? error.resultCode.description)\""
        }
    }

    /// Whether a failure is of the database as a whole, so that any write would have met it and the
    /// same one can succeed later: another process holds it, the disk is full or cannot be read or
    /// written, or the file cannot be changed or opened.
    static func isOfTheDatabase(_ error: Error) -> Bool {
        switch (error as? DatabaseError)?.resultCode {
        case .SQLITE_BUSY, .SQLITE_LOCKED, .SQLITE_FULL, .SQLITE_IOERR, .SQLITE_READONLY, .SQLITE_CANTOPEN: true
        default: false
        }
    }

    /// Whether a failure is of a damaged page. SQLite then commits nothing of the transaction that
    /// met it, but another that keeps off the page succeeds.
    static func isDamage(_ error: Error) -> Bool {
        switch (error as? DatabaseError)?.resultCode {
        case .SQLITE_CORRUPT, .SQLITE_NOTADB: true
        default: false
        }
    }

    /// Closes the file, which folds the write-ahead log into it unless another process has it
    /// open. A read or a write after this throws.
    func close() throws {
        try writer.close()
    }

    /// An in-memory database for tests.
    static func inMemory() throws -> AppDatabase {
        let queue = try DatabaseQueue()
        try migrator.migrate(queue)
        return AppDatabase(writer: queue)
    }

    /// The default location: ~/Library/Application Support/<bundle name>/tattle.sqlite, so
    /// the release app uses Tattle/ and the dev build (make run) Tattle Dev/.
    /// The folder is marked so Spotlight does not index connection history (PRD,
    /// Privacy and retention); Time Machine is left to the user.
    static func openDefault() throws -> AppDatabase {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Tattle"
        let folder = support.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let noIndex = folder.appending(path: ".metadata_never_index")
        if !FileManager.default.fileExists(atPath: noIndex.path) {
            FileManager.default.createFile(atPath: noIndex.path, contents: nil)
        }
        return try AppDatabase(at: folder.appending(path: "tattle.sqlite"))
    }

    private init(writer: any DatabaseWriter) {
        self.writer = writer
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1-schema") { db in
            try db.create(table: "rule") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("kind", .text).notNull()
                t.column("match", .text).notNull()
                t.column("pattern", .text).notNull()
                t.column("owner", .text)
                t.column("purpose", .text).notNull()
                t.column("why", .text)
                t.column("care", .text)
                t.column("category", .text)
                t.column("risk", .text)
                t.column("confidence", .text)
                t.column("source", .text).notNull()
                // Empty, not null: SQLite treats nulls as distinct, so a key with one would
                // never conflict.
                t.column("identity", .text).notNull().defaults(to: "")
                t.column("confirmed", .datetime)
                t.column("created", .datetime).notNull()
                // One rule per item and per program: a re-explained item or a reloaded seed
                // replaces the earlier row instead of piling up duplicates, and an answer
                // about one program with a name must not replace another's.
                t.uniqueKey(["kind", "match", "pattern", "source", "identity"])
            }
            try db.create(table: "setting") { t in
                t.primaryKey("key", .text)
                t.column("value", .text).notNull()
            }
            try db.create(table: "connection") { t in
                t.autoIncrementedPrimaryKey("id")
                // The tracker's key; the same socket reused is a new row each time.
                t.column("key", .text).notNull()
                t.column("proto", .text).notNull()
                t.column("pid", .integer).notNull()
                t.column("uid", .integer).notNull()
                t.column("processName", .text).notNull()
                t.column("appName", .text)
                t.column("appPath", .text)
                t.column("signer", .text)
                t.column("localPort", .integer).notNull()
                t.column("remoteAddress", .text).notNull()
                t.column("remotePort", .integer).notNull()
                t.column("isIPv6", .boolean).notNull()
                t.column("scope", .text).notNull()
                t.column("firstSeen", .datetime).notNull()
                t.column("lastSeen", .datetime).notNull()
                t.column("ended", .datetime)
                t.column("preExisting", .boolean).notNull()
                // Filled by the sniffer; nil until then.
                t.column("name", .text)
                t.column("nameSource", .text)
                t.column("appSigner", .text)
                t.column("direction", .text).notNull().defaults(to: Connection.Direction.outbound.rawValue)
            }
            try db.create(index: "connection_remote", on: "connection", columns: ["remoteAddress"])
            try db.create(index: "connection_firstSeen", on: "connection", columns: ["firstSeen"])
            try db.create(index: "connection_open", on: "connection", columns: ["key"], condition: Column("ended") == nil)
            // Naming a flow, on the main actor, found its rows by address and read each one,
            // tens of thousands for a client that talks to one address all day. No `id` column:
            // every index entry already ends in the row id, so listing it would store it twice.
            try db.create(index: "connection_flow", on: "connection",
                          columns: ["remoteAddress", "localPort", "remotePort", "proto"])
        }
        // The flow index starts with the address too, so this one only cost a write per row.
        migrator.registerMigration("v2-drop-address-index") { db in
            try db.drop(index: "connection_remote")
        }
        // A preset is saved as its text, so one saved earlier would keep its old flags. Only the
        // exact text is moved, and once: an edited command, and the same text typed later, are
        // the user's own.
        migrator.registerMigration("v3-codex-preset-flags") { db in
            try db.execute(
                sql: "UPDATE setting SET value = ? WHERE key = 'provider.command' AND value = ?",
                arguments: [
                    "codex exec --skip-git-repo-check --ephemeral --ignore-user-config --disable shell_tool --disable view_image --disable multi_agent --disable apps --disable plugins --disable image_generation --disable code_mode_host --disable goals --disable sleep_tool -c web_search=disabled -c agents.enabled=false -c skills.include_instructions=false -c include_environment_context=false -c include_permissions_instructions=false -c include_collaboration_mode_instructions=false -c analytics.enabled=false --sandbox read-only -",
                    "codex exec --skip-git-repo-check --ignore-user-config --disable shell_tool --disable view_image --disable multi_agent --disable apps --disable plugins --disable image_generation -c web_search=disabled --sandbox read-only -",
                ])
        }
        return migrator
    }
}
