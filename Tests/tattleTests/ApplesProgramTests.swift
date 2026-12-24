import XCTest
@testable import tattle

/// Every binary here is Apple-signed, as a copy of one of Apple's binaries is.
final class ApplesProgramTests: XCTestCase {
    private let started = Date(timeIntervalSince1970: 1_700_000_000)
    private let appleSigned: (String) -> CodeSignature? = { _ in CodeSignature(signer: .apple) }

    private var machine: [ProcessEntry] {
        [
            ProcessEntry(pid: 0, parentPid: 0, uid: 0, name: "kernel_task", started: started),
            ProcessEntry(pid: 1, parentPid: 0, uid: 0, name: "launchd", path: "/sbin/launchd", started: started),
            ProcessEntry(pid: 70, parentPid: 1, uid: 501, name: "Mail", path: "/System/Applications/Mail.app/Contents/MacOS/Mail", started: started),
            ProcessEntry(pid: 90, parentPid: 1, uid: 65, name: "mDNSResponder", path: "/usr/sbin/mDNSResponder", started: started),
            // cp /usr/sbin/mDNSResponder /tmp
            ProcessEntry(pid: 500, parentPid: 1, uid: 501, name: "mDNSResponder", path: "/private/tmp/mDNSResponder", started: started),
            // exec -a mDNSResponder /bin/bash
            ProcessEntry(pid: 501, parentPid: 1, uid: 501, name: "mDNSResponder", path: "/bin/bash", arguments: ["mDNSResponder"], started: started),
            // /bin/sh ~/mDNSResponder
            ProcessEntry(pid: 502, parentPid: 1, uid: 501, name: "mDNSResponder", path: "/bin/sh", runs: .script(interpreter: "sh"), arguments: ["/bin/sh", "/Users/x/mDNSResponder"], started: started),
        ]
    }

    private let impostors: [(pid: Int32, what: String)] = [
        (500, "a copy outside the system volume"), (501, "a process started under the name"), (502, "a script Apple's shell runs"),
    ]

    func testProcesses() throws {
        let snapshot = ProcessSnapshot.build(entries: machine, previous: nil, signature: appleSigned, responsible: { _ in nil }, takenAt: started)
        XCTAssertEqual(snapshot.item(pid: 90)?.isApplesProgram, true)
        XCTAssertEqual(snapshot.item(pid: 0)?.isApplesProgram, true, "the kernel has no executable")
        for impostor in impostors {
            XCTAssertEqual(snapshot.item(pid: impostor.pid)?.isApplesProgram, false, impostor.what)
        }
        XCTAssertEqual(snapshot.group(id: "/System/Applications/Mail.app")?.isApplesProgram, true)
        XCTAssertEqual(snapshot.group(id: "pid:502")?.isApplesProgram, false, "the script's own row")
    }

    /// Apple's signature on a file says it is part of macOS only where only macOS installs
    /// programs. A copy keeps the signature anywhere, and so does a file a running program moves
    /// over its own, which goes on running what it ran.
    func testApplesSignatureOnAFileElsewhereIsNotPartOfMacOS() throws {
        let child = ProcessEntry(pid: 510, parentPid: 500, uid: 501, name: "sleep", path: "/bin/sleep", started: started)
        let snapshot = ProcessSnapshot.build(entries: machine + [child], previous: nil, signature: appleSigned, responsible: { _ in nil }, takenAt: started)
        let copy = try XCTUnwrap(snapshot.item(pid: 500))
        XCTAssertFalse(copy.isPartOfMacOS)
        XCTAssertEqual(copy.signerText, "Apple, outside macOS", "the row")
        XCTAssertEqual(copy.facts.first { $0.name == "Signed by" }?.value, "Apple, outside macOS", "the detail and the prompt")
        XCTAssertEqual(copy.signature?.isVouchedFor, false, "no green shield")

        let system = try XCTUnwrap(snapshot.group(id: ProcessGroup.systemID))
        XCTAssertEqual(system.members.map(\.pid).sorted(), [0, 1, 90, 501])
        let row = try XCTUnwrap(snapshot.group(id: "pid:500"))
        XCTAssertEqual(row.kind, .process)
        XCTAssertEqual(row.members.map(\.pid).sorted(), [500, 510], "what it starts sits under it, not in macOS")
        XCTAssertEqual(row.signature?.summary, "Apple, outside macOS")

        let installed = try XCTUnwrap(snapshot.item(pid: 90))
        XCTAssertTrue(installed.isPartOfMacOS)
        XCTAssertEqual(installed.signerText, "Apple")
        XCTAssertEqual(installed.signature?.isVouchedFor, true)
    }

    /// A copy of one of Apple's apps, and a copy of Apple's interpreter running a script.
    func testAnAppAndAnInterpreterElsewhereAreNotReadAsApples() throws {
        let app = "/Users/x/Calculator.app"
        let entries = machine + [
            ProcessEntry(pid: 600, parentPid: 1, uid: 501, name: "Calculator", path: "\(app)/Contents/MacOS/Calculator", started: started),
            ProcessEntry(pid: 601, parentPid: 1, uid: 501, name: "job.sh", path: "/private/tmp/sh", runs: .script(interpreter: "sh"), started: started),
        ]
        let signed = CodeSignature(signer: .apple, identifier: "com.apple.calculator")
        let snapshot = ProcessSnapshot.build(entries: entries, previous: nil, signature: { _ in signed }, responsible: { _ in nil }, takenAt: started)
        let group = try XCTUnwrap(snapshot.group(id: app))
        XCTAssertEqual(group.signature?.summary, "Apple, outside macOS")
        XCTAssertEqual(group.identity?.text, "apple:com.apple.calculator:\(app)", "known as that copy, as before")
        XCTAssertEqual(snapshot.group(id: "/System/Applications/Mail.app")?.signature?.summary, "Apple")

        let script = try XCTUnwrap(snapshot.item(pid: 601))
        XCTAssertEqual(script.facts.first { $0.name == "Interpreter signed by" }?.value, "Apple, outside macOS")
        XCTAssertEqual(snapshot.item(pid: 502)?.facts.first { $0.name == "Interpreter signed by" }?.value, "Apple")
    }

    func testAConnectionsOwnerElsewhereIsNotReadAsApples() throws {
        let app = "/Users/x/Calculator.app"
        let list = machine + [ProcessEntry(pid: 600, parentPid: 1, uid: 501, name: "Calculator", path: "\(app)/Contents/MacOS/Calculator", started: started)]
        let byPid = Dictionary(list.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        func live(_ pid: Int32) -> LiveConnection {
            let owner = ConnectionOwner.resolve(pid: pid, in: byPid, runningApp: { _ in nil }, responsible: { _ in nil }, signature: appleSigned)
            return LiveConnection(connection: connection(pid, at: 0), owner: owner, isNew: false)
        }
        let copy = live(500)
        XCTAssertEqual(copy.owner.signature?.summary, "Apple, outside macOS")
        XCTAssertEqual(copy.facts(now: started).first { $0.name == "Signed by" }?.value, "Apple, outside macOS", "the detail")
        XCTAssertEqual(NetworkSnapshot(connections: [copy], takenAt: started).groups.first?.signature?.summary, "Apple, outside macOS", "the row")
        XCTAssertEqual(ConnectionRecord(copy).signer, "Apple, outside macOS", "history")
        XCTAssertNil(NetworkSnapshot(connections: [copy, live(90)], takenAt: started).groups.first?.signature, "not the daemon's signer")

        let calculator = live(600)
        XCTAssertEqual(calculator.owner.appSignature?.summary, "Apple, outside macOS")
        XCTAssertEqual(NetworkSnapshot(connections: [calculator], takenAt: started).groups.first?.signature?.summary, "Apple, outside macOS")
        XCTAssertEqual(ConnectionRecord(calculator).appSigner, "Apple, outside macOS")
        XCTAssertEqual(live(90).owner.signature?.summary, "Apple")
        XCTAssertEqual(live(70).owner.appSignature?.summary, "Apple")
    }

    /// A helper has no plist to say what it runs, so it reads by its own file.
    func testARegisteredItemElsewhereIsNotReadAsApples() {
        func item(_ identifier: String, _ kind: LoginItem.Kind, _ path: String) -> LoginItem {
            LoginItem(identifier: identifier, name: identifier, kind: kind, developerName: nil, teamIdentifier: nil, bundleIdentifier: nil,
                      executablePath: path, url: nil, container: nil, enabled: true, allowed: true, hidden: false, notified: false, legacy: false)
        }
        let snapshot = StartupSnapshot.build(
            launchd: LaunchdReader.Result(items: [], appleCount: 0, unreadable: []),
            loginItems: [
                item("installed", .loginItemHelper, "/System/Applications/Passwords.app/Contents/MacOS/x"),
                item("copy", .loginItemHelper, "/Users/x/Passwords.app/Contents/MacOS/x"),
                item("app", .app, "/Users/x/Calculator.app"),
            ],
            state: LaunchctlState(), signature: appleSigned)
        func summary(_ id: String) -> String? { snapshot.items.first { $0.id == id }?.signature?.summary }
        XCTAssertEqual(summary("installed"), "Apple")
        XCTAssertEqual(summary("copy"), "Apple, outside macOS")
        XCTAssertEqual(summary("app"), "Apple, outside macOS")
    }

    /// One row holds every process by the name; the real daemon's connection is the newest,
    /// so its signature heads the row.
    func testNetworkGroupsCountOnlyWhenEveryConnectionIsApplesProgram() throws {
        let byPid = Dictionary(machine.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        func group(_ pids: [Int32]) throws -> ConnectionGroup {
            let connections = pids.enumerated().map { index, pid in
                let owner = ConnectionOwner.resolve(pid: pid, in: byPid, runningApp: { _ in nil }, responsible: { _ in nil }, signature: appleSigned)
                return LiveConnection(connection: connection(pid, at: -Double(index)), owner: owner, isNew: false)
            }
            let groups = NetworkSnapshot(connections: connections, takenAt: started).groups
            XCTAssertEqual(groups.count, 1)
            return try XCTUnwrap(groups.first)
        }
        XCTAssertTrue(try group([90]).isApplesProgram)
        for impostor in impostors {
            XCTAssertFalse(try group([90, impostor.pid]).isApplesProgram, impostor.what)
        }
    }

    /// A copy of the program is the impostor this tab sees.
    func testPorts() {
        func process(_ pid: Int32, _ path: String) -> ProcessEntry {
            ProcessEntry(pid: pid, parentPid: 1, uid: 0, name: "mDNSResponder", path: path, started: started)
        }
        let processes: [Int32: ProcessEntry] = [90: process(90, "/usr/sbin/mDNSResponder"), 500: process(500, "/private/tmp/mDNSResponder")]
        let snapshot = PortsSnapshot.build(entries: [listener(90), listener(500)], services: .empty,
                                           processes: { processes[$0] }, signature: appleSigned)
        XCTAssertEqual(snapshot.items.map(\.explainKey), ["mDNSResponder:udp/5353", "mDNSResponder:udp/5353"])
        XCTAssertEqual(snapshot.items.map(\.isApplesProgram), [true, false])
        XCTAssertEqual(snapshot.items.map(\.signature?.summary), ["Apple", "Apple, outside macOS"], "the row and the detail")
    }

    /// A daemon that sets itself a title is still the program a shipped rule is about, which it
    /// is asked about by. One of Apple's other programs started under such a title is not, nor
    /// is a copy.
    func testATitledProgramIsStillApples() throws {
        let title = "mDNSResponder: answering queries"
        func titled(_ pid: Int32, _ path: String) -> ProcessEntry {
            ProcessEntry(pid: pid, parentPid: 1, uid: 501, name: "x", path: path, arguments: [title], started: started).named(signature: CodeSignature(signer: .apple))
        }
        let entries = [titled(90, "/usr/sbin/mDNSResponder"), titled(500, "/private/tmp/mDNSResponder"), titled(501, "/usr/libexec/airportd")]
        let byPid = Dictionary(entries.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let expected: [Int32: Bool] = [90: true, 500: false, 501: false]

        let processes = ProcessSnapshot.build(entries: entries, previous: nil, signature: appleSigned, responsible: { _ in nil }, takenAt: started)
        let ports = PortsSnapshot.build(entries: entries.map { listener($0.pid) }, services: .empty, processes: { byPid[$0] }, signature: appleSigned)
        for (pid, isApples) in expected {
            let item = try XCTUnwrap(processes.item(pid: pid))
            XCTAssertEqual(item.name, title)
            XCTAssertEqual(item.explainKey, "mDNSResponder")
            XCTAssertEqual(item.isApplesProgram, isApples, "Processes, pid \(pid)")

            let port = try XCTUnwrap(ports.items.first { $0.pid == pid })
            XCTAssertEqual(port.explainKey, "mDNSResponder:udp/5353")
            XCTAssertEqual(port.isApplesProgram, isApples, "Ports, pid \(pid)")

            let owner = ConnectionOwner.resolve(pid: pid, in: byPid, runningApp: { _ in nil }, responsible: { _ in nil }, signature: appleSigned)
            XCTAssertEqual(owner.explainKey, "mDNSResponder")
            XCTAssertEqual(owner.isApplesProgram, isApples, "Network, pid \(pid)")
        }
    }

    func testIdentitiesAcrossTheTabs() throws {
        // The script's file, not its interpreter or its name.
        let script = ProcessEntry(pid: 700, parentPid: 1, uid: 501, name: "job.sh", path: "/bin/sh", runs: .script(interpreter: "sh"), script: "/x/job.sh", started: started)
        XCTAssertEqual(script.identity(executable: CodeSignature(signer: .apple)), .script(at: "/x/job.sh"))
        var relative = script
        relative.script = "../job.sh"
        XCTAssertNil(relative.identity(executable: nil), "a working directory that cannot be read")
        relative.workingDirectory = "/x/y"
        XCTAssertEqual(relative.identity(executable: nil), .script(at: "/x/job.sh"))
        var unnamed = script
        unnamed.script = nil
        unnamed.runs = .unnamedCode(interpreter: "sh")
        XCTAssertNil(unnamed.identity(executable: CodeSignature(signer: .apple, identifier: "com.apple.sh")))

        // Processes' and Network's rows for one app give one identity, so an answer given in
        // one is shown in the other.
        let mail = "/System/Applications/Mail.app"
        let signed = CodeSignature(signer: .apple, identifier: "com.apple.mail")
        let entry = ProcessEntry(pid: 70, parentPid: 1, uid: 501, name: "Mail", path: "\(mail)/Contents/MacOS/Mail", started: started)
        let processes = ProcessSnapshot.build(entries: [entry], previous: nil, signature: { _ in signed }, responsible: { _ in nil }, takenAt: started)
        let owner = ConnectionOwner.resolve(pid: 70, in: [70: entry], runningApp: { _ in nil }, responsible: { _ in nil }, signature: { _ in signed })
        let network = NetworkSnapshot(connections: [LiveConnection(connection: connection(70, at: 0), owner: owner, isNew: false)], takenAt: started)
        XCTAssertEqual(processes.group(id: mail)?.identity, "apple:com.apple.mail:")
        XCTAssertEqual(try XCTUnwrap(network.groups.first).identity, processes.group(id: mail)?.identity)

        // Two programs that took one name share a Network row, and neither speaks for it.
        func named(_ pid: Int32, _ path: String) -> LiveConnection {
            let entry = ProcessEntry(pid: pid, parentPid: 1, uid: 501, name: "updater", path: path, started: started)
            let owner = ConnectionOwner.resolve(pid: pid, in: [pid: entry], runningApp: { _ in nil }, responsible: { _ in nil },
                                                signature: { _ in CodeSignature(signer: .unsigned) })
            return LiveConnection(connection: connection(pid, at: 0), owner: owner, isNew: false)
        }
        XCTAssertEqual(NetworkSnapshot(connections: [named(1, "/a/updater")], takenAt: started).groups.first?.identity?.text, "unsigned:/a/updater")
        XCTAssertNil(NetworkSnapshot(connections: [named(1, "/a/updater"), named(2, "/b/updater")], takenAt: started).groups.first?.identity)

        // A launch item's is its program's signature, else what its plist says runs.
        var item = StartupItem(id: "a", label: "a", group: .userAgents, name: "a", program: "/bin/sh", arguments: ["-c", "x"], trigger: "", state: .notLoaded,
                               signature: CodeSignature(signer: .unnamed), codeVersion: .line, isLoginItem: false)
        XCTAssertEqual(item.identity, CodeIdentity.command("/bin/sh -c x"))
        item.signature = CodeSignature(signer: .developerID(name: "Acme"), identifier: "com.acme.a", teamIdentifier: "ABCDE12345")
        XCTAssertEqual(item.identity, "team:ABCDE12345:com.acme.a")
        item.signature = CodeSignature(signer: .unsigned)
        item.codeVersion = .file("/x/job")
        XCTAssertEqual(item.identity?.contentFile, "/x/job", "the file its line reaches, when nothing else says which version")
    }

    /// A plist's first word can be a wrapper, which says nothing about the code it starts.
    func testALaunchItemBehindAWrapperIsNotKnownByTheWrapper() {
        func item(_ target: String, _ signature: CodeSignature) -> StartupItem {
            StartupItem(id: "a", label: "a", group: .userAgents, name: "a", program: "/usr/bin/env", arguments: [target], trigger: "", state: .notLoaded,
                        signature: signature, codeVersion: .file(target), isLoginItem: false)
        }
        let unsigned = CodeSignature(signer: .unsigned)
        XCTAssertNotEqual(item("/Users/x/good", unsigned).identity, item("/tmp/evil", unsigned).identity)
        XCTAssertEqual(item("/Users/x/good", unsigned).identity, CodeIdentity.command("/usr/bin/env /Users/x/good", file: "/Users/x/good"))
        let acme = CodeSignature(signer: .developerID(name: "Acme"), identifier: "com.acme.a", teamIdentifier: "ABCDE12345")
        XCTAssertEqual(item("/Users/x/good", acme).identity, "team:ABCDE12345:com.acme.a", "a publisher's code, through any wrapper")
    }

    /// /usr/local is on the Data volume, so a copy placed there is not the program.
    /// /Library/Apple is kept for Apple's updates. Of the other volumes only Preboot's two
    /// cryptexes count: the folder they are in is world-writable, and so a copy can be placed
    /// beside them or in the other folders there.
    func testWhereTheProgramRuns() {
        let apple = CodeSignature(signer: .apple)
        XCTAssertFalse(ApplesProgram.isNamed("mDNSResponder", path: "/usr/local/bin/mDNSResponder", signature: apple))
        XCTAssertTrue(ApplesProgram.isNamed("XProtect", path: "/Library/Apple/System/Library/CoreServices/XProtect.app/Contents/MacOS/XProtect", signature: apple))
        let kept = ApplesProgram.cryptexes(isKept: { _ in true })
        func isInstalled(at folder: String) -> Bool { ApplesProgram.isInstalled(at: "\(folder)/usr/sbin/mDNSResponder", cryptexes: kept) }
        let cryptexes = "/System/Volumes/Preboot/Cryptexes"
        XCTAssertTrue(isInstalled(at: "\(cryptexes)/App"))
        XCTAssertTrue(isInstalled(at: "\(cryptexes)/OS"))
        for folder in [cryptexes, "\(cryptexes)/Incoming", "\(cryptexes)/Incoming/OS", "\(cryptexes)/Rosetta", "\(cryptexes)/ExclaveOS",
                       "\(cryptexes)/Apple", "\(cryptexes)/OS2", "/System/Volumes/Preboot", "/System/Volumes/Data", "/System/Volumes/Update",
                       "/System/Volumes/Data/System/Volumes/Preboot/Cryptexes/App"] {
            XCTAssertFalse(isInstalled(at: folder), folder)
        }
    }

    /// A cryptex is on a volume that is not sealed, in a folder anyone can write to: only its
    /// owner and a flag keep it from being written to or replaced with a copy.
    func testACryptexCountsOnlyWhereItIsKeptForRoot() throws {
        let app = "/System/Volumes/Preboot/Cryptexes/App/usr/libexec/webpushd"
        let system = "/System/Volumes/Preboot/Cryptexes/OS/usr/libexec/webpushd"
        let onlyApp = ApplesProgram.cryptexes(isKept: { $0 == "/System/Volumes/Preboot/Cryptexes/App" })
        XCTAssertTrue(ApplesProgram.isInstalled(at: app, cryptexes: onlyApp))
        XCTAssertFalse(ApplesProgram.isInstalled(at: system, cryptexes: onlyApp), "each is looked at for itself")
        let neither = ApplesProgram.cryptexes(isKept: { _ in false })
        XCTAssertFalse(ApplesProgram.isInstalled(at: app, cryptexes: neither))
        XCTAssertFalse(ApplesProgram.isInstalled(at: system, cryptexes: neither))
        XCTAssertTrue(ApplesProgram.isInstalled(at: "/usr/libexec/webpushd", cryptexes: neither), "the system volume is sealed")

        // The check itself, on folders macOS sets up the same way on every Mac.
        XCTAssertTrue(ApplesProgram.isKept(folder: "/Library"), "root's, closed to others, not to be unlinked")
        XCTAssertFalse(ApplesProgram.isKept(folder: "/Applications"), "its group can write to it")
        XCTAssertFalse(ApplesProgram.isKept(folder: "/usr"), "without the flag")
        let folder = FileManager.default.temporaryDirectory.appending(path: "tattle-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertFalse(ApplesProgram.isKept(folder: folder.path), "the user's own")
        XCTAssertFalse(ApplesProgram.isKept(folder: folder.appending(path: "missing").path))
        let link = folder.appending(path: "link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/Library")
        XCTAssertFalse(ApplesProgram.isKept(folder: link.path), "a link to a folder that is kept")
    }

    /// Safari and WebKit run from the cryptexes, by that path.
    func testWhatRunsFromACryptexIsPartOfMacOS() throws {
        try XCTSkipUnless(ApplesProgram.cryptexes().count == 2, "this Mac's cryptexes are not kept for root")
        let cryptexes = "/System/Volumes/Preboot/Cryptexes"
        let safari = "\(cryptexes)/App/System/Applications/Safari.app"
        let entries = machine + [
            ProcessEntry(pid: 600, parentPid: 1, uid: 501, name: "Safari", path: "\(safari)/Contents/MacOS/Safari", started: started),
            ProcessEntry(pid: 601, parentPid: 1, uid: 501, name: "com.apple.WebKit.Networking",
                         path: "\(cryptexes)/OS/System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.Networking.xpc/Contents/MacOS/com.apple.WebKit.Networking",
                         started: started),
            ProcessEntry(pid: 602, parentPid: 1, uid: 501, name: "webpushd", path: "\(cryptexes)/Incoming/usr/libexec/webpushd", started: started),
        ]
        let snapshot = ProcessSnapshot.build(entries: entries, previous: nil, signature: appleSigned, responsible: { _ in nil }, takenAt: started)
        let row = try XCTUnwrap(snapshot.group(id: safari))
        XCTAssertEqual(row.signature?.summary, "Apple")
        XCTAssertEqual(row.signature?.isVouchedFor, true)
        XCTAssertTrue(row.isApplesProgram, "the shipped rules answer for it")
        let system = try XCTUnwrap(snapshot.group(id: ProcessGroup.systemID))
        XCTAssertTrue(system.members.contains { $0.pid == 601 }, "with no app of its own it is in the macOS row")
        XCTAssertEqual(snapshot.item(pid: 601)?.signerText, "Apple")
        XCTAssertEqual(snapshot.item(pid: 602)?.signerText, "Apple, outside macOS", "beside the cryptexes")
        XCTAssertEqual(snapshot.group(id: "pid:602")?.kind, .process)

        let byPid = Dictionary(entries.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let owner = ConnectionOwner.resolve(pid: 600, in: byPid, runningApp: { _ in nil }, responsible: { _ in nil }, signature: appleSigned)
        XCTAssertEqual(owner.signature?.summary, "Apple")
        XCTAssertEqual(owner.appSignature?.summary, "Apple")
        XCTAssertTrue(owner.isApplesProgram)
    }

    private func connection(_ pid: Int32, at: TimeInterval) -> Connection {
        Connection(id: "\(pid):udp/\(Int(at))", proto: .udp, pid: pid, uid: 501, localPort: 5353,
                   remoteAddress: "224.0.0.251", remotePort: 5353, isIPv6: false, scope: .local, tcpState: nil,
                   firstSeen: started + at, lastSeen: started + at, ended: nil, preExisting: false)
    }

    private func listener(_ pid: Int32) -> SocketEntry {
        SocketEntry(proto: .udp, isIPv6: false, localAddress: "0.0.0.0", localPort: 5353, remoteAddress: "0.0.0.0",
                    remotePort: 0, tcpState: nil, pid: pid, effectivePid: 0, uid: 65)
    }
}
