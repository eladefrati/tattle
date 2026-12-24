import Darwin
import Foundation
import XCTest
@testable import tattle

/// How often the Network tab loses the owner of a connection whose process exits within
/// milliseconds, which a change to its reading is judged by (`network-names.md` in the
/// verify-tattle skill). A helper (`Tests/quick-exit-helper.c`) connects to a loopback listener
/// and exits a set time later. The accept stands in for the sniffer seeing the opening: the
/// flow's opened event is delivered as the sniffer delivers its events, and the reading the
/// observer makes for it is waited for, with the helper's socket made to look like a
/// connection on the local network. Prints, for each lifetime, how many of the helper's rows read
/// `pid <n>`, were named without a path (the helper exited after its record was taken, so only
/// the kernel's name for it was read), read `unknown process`, were named, were in history
/// alone (the reading that showed the row and the one that closed it were folded one after the
/// other, between two looks at the list), or were missing (the socket had closed by the
/// reading), and how long after the event the rows were there; it
/// asserts nothing about them, since the counts depend on the machine and its load. Runs only when `TATTLE_SIM_HELPER` names the built helper;
/// `TATTLE_SIM_RUNS` sets the runs per lifetime (20), `TATTLE_SIM_LIFETIMES` the lifetimes in
/// milliseconds, separated by commas (26,29,32,35,38,42), and `TATTLE_SIM_LABEL` the printed label.
/// With `TATTLE_SIM_SECOND` set to a number of milliseconds, each run first starts a helper that
/// outlives it, delivers its event and waits that long, so the helper counted is a later flow of
/// a burst, opening after the observer has begun on the first.
final class QuickExitSimulationTests: XCTestCase {
    @MainActor
    func testOwnersOfProcessesThatExitQuickly() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let helper = environment["TATTLE_SIM_HELPER"] else {
            throw XCTSkip("set TATTLE_SIM_HELPER to the helper built from Tests/quick-exit-helper.c")
        }
        let runs = Int(environment["TATTLE_SIM_RUNS"] ?? "") ?? 20
        let label = environment["TATTLE_SIM_LABEL"] ?? "this build"
        let lifetimes = environment["TATTLE_SIM_LIFETIMES"].map { $0.split(separator: ",").compactMap { Int($0) } } ?? [26, 29, 32, 35, 38, 42]
        let secondAfter = environment["TATTLE_SIM_SECOND"].flatMap { Int($0) }

        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, size) } }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(Darwin.listen(listener, 64), 0)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(listener, $0, &size) } }
        let port = UInt16(bigEndian: address.sin_port)

        let database = try AppDatabase.inMemory()
        // A sniffer with no interface to capture on opens nothing; its events are the ones
        // delivered here.
        var deliver: (@Sendable ([FlowEvent]) -> Void)?
        let store = ConnectionStore(database: database)
        let observer = NetworkObserver(store: store, rules: try RuleStore(database: database),
                                       settings: try AppSettings(store: SettingsStore(database: database)),
                                       socketTable: { Self.onLocalNetwork(try SocketTable.read(), port: port) },
                                       sniffer: { onEvents, onStatus in
                                           deliver = onEvents
                                           return Sniffer(open: { _ in throw CaptureError.open(errno: EACCES) }, host: Sniffer.Host(primaryInterface: { nil }),
                                                          onEvents: onEvents, onStatus: onStatus)
                                       })
        // No reading on a timer: only those the openings start.
        observer.start(every: .seconds(86400))
        defer { observer.stop() }
        let opened = try XCTUnwrap(deliver)
        // The first reading, which starting begins, takes every socket as already open and
        // reads all their owners; a reading asked for while it runs is put off until it ends.
        // So wait for it, then for one begun after it, which settles the rest.
        let ready = Date().addingTimeInterval(120)
        while observer.snapshot == nil, Date() < ready { try await Task.sleep(for: .milliseconds(5)) }
        let first = try XCTUnwrap(observer.snapshot?.takenAt, "the first reading did not end in two minutes")
        while observer.snapshot?.takenAt == first, Date() < ready {
            await observer.poll()
            try await Task.sleep(for: .milliseconds(5))
        }
        await observer.poll()
        for lifetime in lifetimes {
            var exited = 0, pathless = 0, unknown = 0, named = 0, historyOnly = 0, missing = 0, failed = 0
            var waits: [Double] = []
            /// Starts a helper, takes its connection and delivers its opened event.
            func open(lifetime: Int) -> (pid: pid_t, connection: Int32)? {
                var pid: pid_t = 0
                let argv = [strdup(helper), strdup(String(port)), strdup(String(lifetime)), nil]
                defer { argv.forEach { free($0) } }
                guard posix_spawn(&pid, helper, nil, nil, argv, environ) == 0 else { return nil }
                var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                guard Darwin.poll(&waiting, 1, 2000) == 1 else {
                    waitpid(pid, nil, 0)
                    return nil
                }
                var peer = sockaddr_in()
                var peerSize = socklen_t(MemoryLayout<sockaddr_in>.size)
                let connection = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(listener, $0, &peerSize) } }
                opened([FlowEvent(key: FlowKey(proto: .tcp, localPort: UInt16(bigEndian: peer.sin_port), remote: IPAddress(bytes: [10, 99, 0, 1]), remotePort: port),
                                  kind: .opened, start: Date().timeIntervalSince1970)])
                return (pid, connection)
            }
            for _ in 0..<runs {
                let first = secondAfter == nil ? nil : open(lifetime: 300)
                defer {
                    if let first {
                        Darwin.close(first.connection)
                        waitpid(first.pid, nil, 0)
                    }
                }
                if let secondAfter { try await Task.sleep(for: .milliseconds(secondAfter)) }
                guard let (pid, connection) = open(lifetime: lifetime) else {
                    failed += 1
                    continue
                }
                // The reading the event starts shows the helper's row, if any reading does.
                let delivered = Date()
                let deadline = delivered.addingTimeInterval(0.25)
                while observer.snapshot?.connections.contains(where: { $0.connection.pid == pid }) != true, Date() < deadline {
                    try await Task.sleep(for: .milliseconds(1))
                }
                if let owner = observer.snapshot?.connections.first(where: { $0.connection.pid == pid })?.owner {
                    waits.append(Date().timeIntervalSince(delivered) * 1000)
                    if owner == .unknown {
                        unknown += 1
                    } else if owner.processName == "pid \(pid)" {
                        exited += 1
                    } else if owner.path == nil {
                        pathless += 1
                    } else {
                        named += 1
                    }
                } else if try store.history(remoteAddress: "10.99.0.1").contains(where: { $0.pid == pid }) {
                    historyOnly += 1
                } else {
                    missing += 1
                }
                Darwin.close(connection)
                var status: Int32 = 0
                waitpid(pid, &status, 0)
                if status != 0 { failed += 1 }
                try await Task.sleep(for: .milliseconds(30))
            }
            waits.sort()
            let row = waits.isEmpty ? "none" : String(format: "%.0f to %.0f ms, median %.0f", waits[0], waits[waits.count - 1], waits[waits.count / 2])
            print("SIM \(label) lifetime \(lifetime) ms: runs \(runs), pid-N \(exited), no path \(pathless), unknown \(unknown), named \(named), in history alone \(historyOnly), missing \(missing), helper failures \(failed), row after \(row)")
        }
    }

    /// The helper's end of each loopback connection to `port`, as if both ends were on the local
    /// network, where the tracker takes it as a connection.
    private static func onLocalNetwork(_ entries: [SocketEntry], port: UInt16) -> [SocketEntry] {
        entries.map { entry in
            guard entry.remotePort == port, SocketEntry.isLoopback(entry.remoteAddress) else { return entry }
            var entry = entry
            entry.localAddress = "10.99.0.2"
            entry.remoteAddress = "10.99.0.1"
            return entry
        }
    }
}
