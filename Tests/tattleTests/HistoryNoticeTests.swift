import AppKit
import GRDB
import os
import SwiftUI
import XCTest
@testable import tattle

/// The Network tab, in a window that is never shown, says above its list when the connection
/// history cannot be saved or could not be read, for as long as that is so.
@MainActor
final class HistoryNoticeTests: XCTestCase {
    private static let unread = "Connection history could not be read when Tattle started, so addresses reached before then show as first contacts: the database is damaged"
    private static let unsaved = "Connection history is not being saved: the disk is full"

    /// An observer over a table of the test's, and the tab that shows it.
    @MainActor
    private final class Tab {
        let network: NetworkObserver
        let panel: PanelState
        let sockets = OSAllocatedUnfairLock(initialState: [SocketEntry]())
        private let host: NSHostingView<AnyView>
        private let window: NSWindow

        init(_ database: AppDatabase) throws {
            let (rules, settings) = (try RuleStore(database: database), try AppSettings(store: SettingsStore(database: database)))
            network = NetworkObserver(
                store: ConnectionStore(database: database), rules: rules, settings: settings,
                socketTable: { [sockets] in sockets.withLock { $0 } }, processRecords: { nil },
                sniffer: { onEvents, onStatus in
                    Sniffer(open: { _ in throw CaptureError.noInterface }, host: Sniffer.Host(primaryInterface: { nil }), onEvents: onEvents, onStatus: onStatus)
                })
            panel = PanelState(sampler: ResourceSampler(), network: network, processes: ProcessesObserver(entries: { _ in [] }),
                               ports: PortsObserver(loadServices: { .empty }, socketTable: { [] }, processes: { [] }),
                               startup: StartupObserver(read: { _ in StartupSnapshot(items: [], appleCount: 0) }),
                               settings: settings, rules: rules, explainer: Explainer(store: rules, settings: settings))
            // SwiftUI builds its accessibility elements only for an app that is being read.
            NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let size = NSRect(x: 0, y: 0, width: 480, height: 636)
            host = NSHostingView(rootView: AnyView(NetworkTab(state: panel).environment(PanelRouter())))
            window = NSWindow(contentRect: size, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
        }

        func close() {
            network.stop()
            window.contentView = nil
            window.close()
        }

        /// The connections open from here on, by local port, each to an address of its own.
        func open(_ ports: Range<UInt16>) {
            sockets.withLock {
                $0 = ports.map {
                    SocketEntry(proto: .tcp, isIPv6: false, localAddress: "192.0.2.1", localPort: $0, remoteAddress: "17.1.\($0 >> 8).\($0 & 0xff)", remotePort: 443,
                                tcpState: SocketEntry.tcpEstablished, pid: 9_000_161, effectivePid: 0, uid: 501)
                }
            }
        }

        /// A reading, and what it changes written to history.
        func read() async {
            await network.poll()
            network.writeHistory()
        }

        /// Checks what is said of the history, and that the tab shows it once it is drawn again.
        func expect(_ notice: String?, _ why: String = "", line: UInt = #line) async throws {
            XCTAssertEqual(network.historyNotice, notice, why, line: line)
            func texts(under element: AnyObject) -> [String] {
                let value: (() -> Any?)? = element.accessibilityValue
                return [element.accessibilityLabel?(), value?() as? String].compactMap { $0 }
                    + (element.accessibilityChildren?() ?? []).flatMap { texts(under: $0 as AnyObject) }
            }
            var all: [String] = []
            let deadline = Date().addingTimeInterval(10)
            repeat {
                try await Task.sleep(for: .milliseconds(20))
                host.layoutSubtreeIfNeeded()
                all = texts(under: host)
            } while Set(all.filter { $0.contains("history") }) != Set([notice].compactMap(\.self)) && Date() < deadline
            XCTAssertFalse(Set(all).isDisjoint(with: ["First contact", "Seen before"]), "the list is shown: \(all)", line: line)
            XCTAssertEqual(Set(all.filter { $0.contains("history") }), Set([notice].compactMap(\.self)), why, line: line)
        }
    }

    private func tab(_ database: AppDatabase) throws -> Tab {
        let tab = try Tab(database)
        addTeardownBlock { @MainActor in tab.close() }
        return tab
    }

    /// Leaves the database no room to grow, as a full disk does, or takes that back.
    private func setFull(_ full: Bool, _ database: AppDatabase) throws {
        try database.writer.write { db in
            let pages = try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 0
            try db.execute(sql: "PRAGMA max_page_count = \(full ? pages : 1_000_000)")
        }
    }

    func testAHistoryThatIsNotBeingSavedIsSaidUntilItIs() async throws {
        let database = try AppDatabase.inMemory()
        let tab = try tab(database)
        tab.open(50000..<50002)
        await tab.read()
        try await tab.expect(nil)

        try setFull(true, database)
        tab.open(50000..<50200)
        await tab.read()
        try await tab.expect(Self.unsaved)
        await tab.read()
        try await tab.expect(Self.unsaved, "a reading that finds nothing new does not end it")
        tab.open(50000..<50199)
        await tab.read()
        try await tab.expect(Self.unsaved, "nor one that needs no more room")

        try setFull(false, database)
        await tab.read()
        try await tab.expect(nil, "what was kept is written, with nothing new")
        let rows = try await database.writer.read { try ConnectionRecord.fetchCount($0) }
        XCTAssertEqual(rows, 200)
    }

    /// A history file of an earlier run with a damaged page among the oldest rows: reading them
    /// all fails, and new rows are still written.
    private func damagedHistory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "tattle-damaged-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "tattle.sqlite")
        let queue = try DatabaseQueue(path: url.path)
        try AppDatabase.migrator.migrate(queue)
        let now = Date()
        try queue.write { db in
            for number in 0..<400 {
                try db.execute(sql: """
                    INSERT INTO connection (key, proto, pid, uid, processName, appPath, localPort, remoteAddress, remotePort, isIPv6, scope, firstSeen, lastSeen, ended, preExisting, direction)
                    VALUES (?, 'tcp', 1, 501, 'x', ?, 50000, '17.1.195.80', 443, 0, 'remote', ?, ?, ?, 0, 'outbound')
                    """, arguments: ["k\(number)", "/x/row-\(number)-", now, now, now])
            }
        }
        try queue.close()
        // The path is in no index, so the page that holds it is one of the table's own.
        var file = try Data(contentsOf: url)
        let page = try XCTUnwrap(file.range(of: Data("/x/row-100-".utf8))).lowerBound / 4096 * 4096
        file.replaceSubrange(page..<page + 8, with: Data(repeating: 0xff, count: 8))
        try file.write(to: url)
        return url
    }

    func testAHistoryUnreadAtLaunchIsSaidForTheWholeRun() async throws {
        let database = try AppDatabase(at: try damagedHistory())
        XCTAssertThrowsError(try ConnectionStore(database: database).knownAddresses())
        let tab = try tab(database)
        tab.open(49500..<49501)
        tab.network.start(every: .seconds(3600))
        let deadline = Date().addingTimeInterval(10)
        while tab.network.snapshot == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        // 17.1.195.80, which every earlier row reached.
        tab.open(49500..<50001)
        await tab.read()
        let row = try XCTUnwrap(tab.network.snapshot?.connections.first { $0.connection.localPort == 50000 })
        XCTAssertTrue(row.isNew, "what the notice says of addresses reached before")
        let written = try await database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM connection WHERE id > 400") }
        XCTAssertEqual(written, 501, "the readings' rows were saved")
        try await tab.expect(Self.unread)

        try setFull(true, database)
        tab.open(49500..<50300)
        await tab.read()
        try await tab.expect(Self.unsaved, "what is lost now comes first")
        try setFull(false, database)
        tab.open(49500..<50301)
        await tab.read()
        try await tab.expect(Self.unread)
    }
}
