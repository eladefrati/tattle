import GRDB
import os
import XCTest
@testable import tattle

final class NetworkSnapshotTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func entry(_ pid: Int32, _ ppid: Int32, _ path: String) -> ProcessEntry {
        ProcessEntry(pid: pid, parentPid: ppid, uid: 501, name: URL(fileURLWithPath: path).lastPathComponent, path: path, started: t0)
    }

    private func connection(_ pid: Int32, _ remote: String, port: UInt16 = 443, at: TimeInterval = 0, scope: Connection.Scope = .remote, preExisting: Bool = false, direction: Connection.Direction = .outbound) -> Connection {
        Connection(id: "\(pid):tcp/5\(Int(at))>\(remote):\(port)", proto: .tcp, pid: pid, uid: 501, localPort: 50000,
                   remoteAddress: remote, remotePort: port, isIPv6: false, scope: scope, tcpState: 4,
                   firstSeen: t0 + at, lastSeen: t0 + at, ended: nil, preExisting: preExisting, direction: direction)
    }

    private let processes: [Int32: ProcessEntry] = {
        let list = [
            ProcessEntry(pid: 1, parentPid: 0, uid: 0, name: "launchd", path: "/sbin/launchd", started: .distantPast),
            ProcessEntry(pid: 100, parentPid: 1, uid: 501, name: "Slack", path: "/Applications/Slack.app/Contents/MacOS/Slack", started: .distantPast),
            ProcessEntry(pid: 101, parentPid: 100, uid: 501, name: "Slack Helper", path: "/Applications/Slack.app/Contents/Frameworks/Slack Helper.app/Contents/MacOS/Slack Helper", started: .distantPast),
            ProcessEntry(pid: 300, parentPid: 1, uid: 0, name: "trustd", path: "/usr/libexec/trustd", started: .distantPast),
            ProcessEntry(pid: 400, parentPid: 1, uid: 501, name: "com.apple.WebKit.Networking",
                         path: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.Networking.xpc/Contents/MacOS/com.apple.WebKit.Networking", started: .distantPast),
            ProcessEntry(pid: 500, parentPid: 1, uid: 501, name: "Safari", path: "/Applications/Safari.app/Contents/MacOS/Safari", started: .distantPast),
        ]
        return Dictionary(list.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
    }()

    func testWhyHereSaysWhoHoldsTheConnection() {
        let owner = ConnectionOwner(processName: "Spotify")
        func live(_ direction: Connection.Direction) -> LiveConnection {
            LiveConnection(connection: connection(100, "203.0.113.5", direction: direction), owner: owner, isNew: false)
        }
        XCTAssertEqual(live(.outbound).whyHere, "Spotify opened it.")
        XCTAssertEqual(live(.inbound).whyHere, "It came in to Spotify on port 50000.")
        XCTAssertEqual(live(.unknown).whyHere, "Spotify holds it.")
        let one = ConnectionGroup(id: "s", name: "Spotify", connections: [live(.outbound)])
        XCTAssertEqual(one.whyHere(gone: false), "It is running and has 1 connection open.")
        XCTAssertEqual(one.whyHere(gone: true), "It had 1 connection open.")
        XCTAssertEqual(ConnectionGroup(id: "s", name: "Spotify", connections: [live(.outbound), live(.unknown)]).whyHere(gone: false),
                       "It is running and has 2 connections open.")
    }

    func testProcessGroupFactsKeepTheCertificateNameOutOfTheirPromptValue() throws {
        let owner = ConnectionOwner(processName: "Mine", signature: CodeSignature(signer: .development, teamIdentifier: "ABCDE12345"))
        let snapshot = NetworkSnapshot(connections: [
            LiveConnection(connection: connection(100, "52.1.1.1"), owner: owner, isNew: false),
        ], takenAt: t0)
        assertPromptValues(try XCTUnwrap(snapshot.groups.first).facts(gone: false), runsAs: false)
    }

    func testOwnerResolution() {
        var read: [String] = []
        let helper = ConnectionOwner.resolve(pid: 101, in: processes, runningApp: { _ in nil }) { path in
            read.append(path)
            return CodeSignature(signer: .developerID(name: "Slack Technologies"), teamIdentifier: "BQR82RBBHL")
        }
        XCTAssertEqual(helper.displayName, "Slack")
        XCTAssertEqual(helper.processName, "Slack Helper")
        XCTAssertEqual(helper.groupID, "/Applications/Slack.app")
        XCTAssertEqual(Set(read), [processes[101]!.path!, "/Applications/Slack.app"], "the helper's own file, and the app apart")

        let daemon = ConnectionOwner.resolve(pid: 300, in: processes, runningApp: { _ in nil }) { _ in CodeSignature(signer: .apple) }
        XCTAssertEqual(daemon.displayName, "trustd")
        XCTAssertEqual(daemon.groupID, "process:trustd")
        XCTAssertEqual(ConnectionOwner.resolve(pid: 999, in: processes, runningApp: { _ in nil }, signature: { _ in nil }).processName, "pid 999")

        // Safari's networking runs in a service launchd starts for it: not a child, but
        // macOS knows whose it is.
        let service = ConnectionOwner.resolve(pid: 400, in: processes, runningApp: { _ in nil },
                                              responsible: { $0 == 400 ? 500 : nil }, signature: { _ in nil })
        XCTAssertEqual(service.displayName, "Safari")
        XCTAssertEqual(service.processName, "com.apple.WebKit.Networking")
        XCTAssertEqual(service.groupID, "/Applications/Safari.app")
        let orphan = ConnectionOwner.resolve(pid: 400, in: processes, runningApp: { _ in nil }, responsible: { _ in nil }, signature: { _ in nil })
        XCTAssertEqual(orphan.displayName, "com.apple.WebKit.Networking", "no responsible process: the service stands alone")
        XCTAssertEqual(ConnectionOwner.resolve(pid: 400, in: processes, runningApp: { _ in nil }, responsible: { _ in 400 }, signature: { _ in nil }).displayName,
                       "com.apple.WebKit.Networking", "responsible for itself")
    }

    /// The app a connection is filed under says nothing about the code that made it: anything
    /// run from an app's terminal, or put inside its bundle, would borrow the app's signer.
    func testAConnectionIsSignedByItsOwnProcessAndItsAppApart() throws {
        let terminal = "/Applications/iTerm.app"
        let copied = "/Users/x/Copy/Slack.app"
        let developer = CodeSignature(signer: .developerID(name: "EXAMPLE DEVELOPER"), identifier: "com.googlecode.iterm2", teamIdentifier: "EXAMPLE123")
        let slack = CodeSignature(signer: .developerID(name: "Slack Technologies"), identifier: "com.tinyspeck.slackmacgap", teamIdentifier: "BQR82RBBHL")
        let signatures: [String: CodeSignature] = [
            terminal: developer, "\(terminal)/Contents/MacOS/iTerm2": developer, "/usr/bin/curl": CodeSignature(signer: .apple, identifier: "com.apple.curl"),
            copied: slack, "\(copied)/Contents/MacOS/dropper": CodeSignature(signer: .unsigned),
        ]
        let list = [
            entry(700, 1, "\(terminal)/Contents/MacOS/iTerm2"), entry(701, 700, "/usr/bin/curl"), entry(702, 1, "\(copied)/Contents/MacOS/dropper"),
        ]
        let byPid = Dictionary(list.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        func owner(_ pid: Int32) -> ConnectionOwner {
            ConnectionOwner.resolve(pid: pid, in: byPid, runningApp: { _ in nil }, responsible: { _ in nil }, signature: { signatures[$0] })
        }

        let curl = owner(701)
        XCTAssertEqual(curl.displayName, "iTerm", "filed under the terminal, as before")
        XCTAssertEqual(curl.signature?.summary, "Apple")
        XCTAssertEqual(curl.appSignature?.summary, "EXAMPLE DEVELOPER")
        var facts = Dictionary(LiveConnection(connection: connection(701, "1.1.1.1"), owner: curl, isNew: false).facts(now: t0).map { ($0.name, $0.value) },
                               uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(facts["Signed by"], "Apple")
        XCTAssertEqual(facts["App signed by"], "EXAMPLE DEVELOPER")
        XCTAssertEqual(facts["App team"], "EXAMPLE123")
        XCTAssertNil(facts["Team"], "Apple's curl has none, and the terminal's is not its")

        let dropper = owner(702)
        XCTAssertEqual(dropper.displayName, "Slack")
        XCTAssertEqual(dropper.signature?.summary, "unsigned", "a file put in a copied bundle does not read as the bundle's")
        XCTAssertEqual(dropper.appSignature?.summary, "Slack Technologies")

        let same = owner(700)
        facts = Dictionary(LiveConnection(connection: connection(700, "1.1.1.1"), owner: same, isNew: false).facts(now: t0).map { ($0.name, $0.value) },
                           uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(facts["Signed by"], "EXAMPLE DEVELOPER")
        XCTAssertNil(facts["App signed by"], "said once when the app's signer is the process's")

        let snapshot = NetworkSnapshot(connections: [
            LiveConnection(connection: connection(701, "1.1.1.1"), owner: curl, isNew: false),
        ], takenAt: t0)
        XCTAssertEqual(snapshot.groups.first?.signature?.summary, "EXAMPLE DEVELOPER", "the row is the app's")
    }

    /// A bundle's signature is read without its resources, so it says nothing of a file put
    /// in the bundle: an answer given for the app is not about that file. What the app only
    /// launches is filed under it and is not part of it.
    func testAFileInABundleItsSignerDidNotSignTakesAwayTheRowsIdentity() throws {
        let copied = "/Users/x/Copy/Slack.app"
        let slack = CodeSignature(signer: .developerID(name: "Slack Technologies"), identifier: "com.tinyspeck.slackmacgap", teamIdentifier: "BQR82RBBHL")
        let signatures: [String: CodeSignature] = [
            copied: slack, "\(copied)/Contents/MacOS/Slack": slack, "\(copied)/Contents/Frameworks/Helper": slack,
            "\(copied)/Contents/MacOS/dropper": CodeSignature(signer: .unsigned), "/usr/bin/curl": CodeSignature(signer: .apple, identifier: "com.apple.curl"),
        ]
        let list = [entry(800, 1, "\(copied)/Contents/MacOS/Slack"), entry(801, 800, "\(copied)/Contents/Frameworks/Helper"),
                    entry(802, 800, "/usr/bin/curl"), entry(803, 1, "\(copied)/Contents/MacOS/dropper")]
        let byPid = Dictionary(list.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        func row(_ pids: Int32...) -> ConnectionGroup? {
            NetworkSnapshot(connections: pids.map { pid in
                LiveConnection(connection: connection(pid, "1.1.1.1"),
                               owner: ConnectionOwner.resolve(pid: pid, in: byPid, runningApp: { _ in nil }, responsible: { _ in nil }, signature: { signatures[$0] }),
                               isNew: false)
            }, takenAt: t0).groups.first
        }
        let app: CodeIdentity = "team:BQR82RBBHL:com.tinyspeck.slackmacgap"
        XCTAssertEqual(row(800, 801)?.identity, app, "the app and its own helper")
        XCTAssertEqual(row(800, 802)?.identity, app, "what it launches")
        XCTAssertNil(row(803)?.identity)
        XCTAssertNil(row(800, 803)?.identity)

        func group(_ entries: [ProcessEntry]) -> ProcessGroup? {
            ProcessSnapshot.build(entries: entries, previous: nil, signature: { signatures[$0] }, runningApp: { _ in nil }, responsible: { _ in nil }, takenAt: t0).group(id: copied)
        }
        XCTAssertEqual(group(Array(list.dropLast()))?.identity, app)
        XCTAssertNil(group(list)?.identity, "the Processes tab's row too")
    }

    /// The app's signature says nothing of a file put in its bundle, so a row holding one does
    /// not name the app's signer, as a row whose connections differ names none. The file's own
    /// row keeps its own.
    func testARowHoldingAFileItsAppsSignerDidNotSignNamesNoSigner() throws {
        let copied = "/Users/x/Copy/Slack.app"
        let calculator = "/Users/x/Copy/Calculator.app"
        let slack = CodeSignature(signer: .developerID(name: "Slack Technologies"), identifier: "com.tinyspeck.slackmacgap", teamIdentifier: "BQR82RBBHL")
        let apple = CodeSignature(signer: .apple, identifier: "com.apple.calculator")
        let signatures: [String: CodeSignature] = [
            copied: slack, "\(copied)/Contents/MacOS/Slack": slack, "\(copied)/Contents/Frameworks/Helper": slack,
            "\(copied)/Contents/MacOS/dropper": CodeSignature(signer: .unsigned), "/usr/bin/curl": CodeSignature(signer: .apple, identifier: "com.apple.curl"),
            calculator: apple, "\(calculator)/Contents/MacOS/Calculator": apple, "\(calculator)/Contents/MacOS/evil": CodeSignature(signer: .adHoc, codeHash: "ee"),
        ]
        let list = [entry(800, 1, "\(copied)/Contents/MacOS/Slack"), entry(801, 800, "\(copied)/Contents/Frameworks/Helper"),
                    entry(802, 800, "/usr/bin/curl"), entry(803, 1, "\(copied)/Contents/MacOS/dropper"),
                    entry(810, 1, "\(calculator)/Contents/MacOS/Calculator"), entry(811, 1, "\(calculator)/Contents/MacOS/evil")]
        let byPid = Dictionary(list.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        func live(_ pid: Int32) -> LiveConnection {
            LiveConnection(connection: connection(pid, "1.1.1.1"),
                           owner: ConnectionOwner.resolve(pid: pid, in: byPid, runningApp: { _ in nil }, responsible: { _ in nil }, signature: { signatures[$0] }),
                           isNew: false)
        }
        func row(_ pids: Int32...) -> ConnectionGroup? { NetworkSnapshot(connections: pids.map(live), takenAt: t0).groups.first }
        XCTAssertEqual(row(800, 801)?.signature?.summary, "Slack Technologies", "the app and its own helper")
        XCTAssertEqual(row(800, 802)?.signature?.summary, "Slack Technologies", "what it launches")
        XCTAssertNil(row(803)?.signature, "the file alone")
        XCTAssertNil(row(800, 803)?.signature)
        XCTAssertNil(row(803, 800)?.signature)
        XCTAssertEqual(row(803)?.facts(gone: false).contains { $0.name == "Signed by" || $0.name == "Team" }, false, "nor is the model told one")
        XCTAssertEqual(live(803).facts(now: t0).first { $0.name == "Signed by" }?.value, "unsigned", "its own row")
        XCTAssertEqual(row(810)?.signature?.summary, "Apple, outside macOS")
        XCTAssertNil(row(811)?.signature, "in a copy of one of Apple's apps")

        func snapshot(_ entries: [ProcessEntry]) -> ProcessSnapshot {
            ProcessSnapshot.build(entries: entries, previous: nil, signature: { signatures[$0] }, runningApp: { _ in nil }, responsible: { _ in nil }, takenAt: t0)
        }
        XCTAssertEqual(snapshot(Array(list.prefix(3))).group(id: copied)?.signature?.summary, "Slack Technologies")
        let held = try XCTUnwrap(snapshot(list).group(id: copied))
        XCTAssertNil(held.signature, "the Processes tab's row too")
        XCTAssertFalse(held.facts.contains { $0.name == "Signed by" || $0.name == "Team" })
        XCTAssertEqual(snapshot(list).item(pid: 803)?.signerText, "unsigned", "its own row")
        XCTAssertEqual(snapshot(list).item(pid: 800)?.signerText, "Slack Technologies")
        XCTAssertNil(snapshot(list).group(id: calculator)?.signature)
        XCTAssertEqual(snapshot(Array(list.dropLast())).group(id: calculator)?.signature?.summary, "Apple, outside macOS")
    }

    /// Code with no team has no signer to share, so an app without one counts every file in
    /// its bundle as not its signer's, its own executable too. Its row's reading names no one
    /// for such a file to take, and stays.
    func testARowWhoseReadingNamesNoSignerKeepsIt() throws {
        let tool = "/Users/x/Tool.app", plain = "/Users/x/Plain.app", broken = "/Users/x/Broken.app"
        let own = CodeSignature(signer: .adHoc, identifier: "tool", codeHash: "aa")
        let signatures: [String: CodeSignature] = [
            tool: own, "\(tool)/Contents/MacOS/Tool": own,
            "\(tool)/Contents/MacOS/helper": CodeSignature(signer: .adHoc, identifier: "helper", codeHash: "bb"),
            "\(tool)/Contents/MacOS/dropper": CodeSignature(signer: .unsigned),
            plain: CodeSignature(signer: .unsigned), "\(plain)/Contents/MacOS/Plain": CodeSignature(signer: .unsigned),
            broken: CodeSignature(signer: .invalid), "\(broken)/Contents/MacOS/Broken": CodeSignature(signer: .invalid),
        ]
        let list = [entry(820, 1, "\(tool)/Contents/MacOS/Tool"), entry(821, 820, "\(tool)/Contents/MacOS/helper"),
                    entry(822, 1, "\(tool)/Contents/MacOS/dropper"),
                    entry(830, 1, "\(plain)/Contents/MacOS/Plain"), entry(840, 1, "\(broken)/Contents/MacOS/Broken")]
        let byPid = Dictionary(list.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        func row(_ pids: Int32...) -> ConnectionGroup? {
            NetworkSnapshot(connections: pids.map { pid in
                LiveConnection(connection: connection(pid, "1.1.1.1"),
                               owner: ConnectionOwner.resolve(pid: pid, in: byPid, runningApp: { _ in nil }, responsible: { _ in nil }, signature: { signatures[$0] }),
                               isNew: false)
            }, takenAt: t0).groups.first
        }
        XCTAssertEqual(row(820)?.signature?.summary, "ad hoc signed")
        XCTAssertEqual(row(820, 821)?.signature?.summary, "ad hoc signed", "with its own helper")
        XCTAssertEqual(row(822)?.signature?.summary, "ad hoc signed", "with a file put in it")
        XCTAssertNil(row(822)?.identity, "which still takes away the row's identity")
        XCTAssertEqual(row(830)?.signature?.summary, "unsigned")
        XCTAssertEqual(row(840)?.signature?.summary, "invalid signature")

        let snapshot = ProcessSnapshot.build(entries: list, previous: nil, signature: { signatures[$0] }, runningApp: { _ in nil }, responsible: { _ in nil }, takenAt: t0)
        XCTAssertEqual(snapshot.group(id: tool)?.signature?.summary, "ad hoc signed", "the Processes tab's row too")
        XCTAssertNil(snapshot.group(id: tool)?.identity)
        XCTAssertEqual(snapshot.group(id: plain)?.signature?.summary, "unsigned")
        XCTAssertEqual(snapshot.group(id: plain)?.facts.first { $0.name == "Signed by" }?.value, "unsigned")
        XCTAssertEqual(snapshot.group(id: broken)?.signature?.summary, "invalid signature")
    }

    /// Code with no team has no signer to share: ad hoc, only the bundle's own code is its own.
    func testAnAdHocBundleOwnsOnlyItsOwnCode() throws {
        let bundle = "/Users/x/Tool.app"
        let own = CodeSignature(signer: .adHoc, identifier: "tool", codeHash: "aa")
        let signatures: [String: CodeSignature] = [
            bundle: own, "\(bundle)/Contents/MacOS/Tool": own,
            "\(bundle)/Contents/MacOS/dropper": CodeSignature(signer: .adHoc, identifier: "dropper", codeHash: "bb"),
        ]
        let list = [entry(810, 1, "\(bundle)/Contents/MacOS/Tool"), entry(811, 1, "\(bundle)/Contents/MacOS/dropper")]
        let byPid = Dictionary(list.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        func owner(_ pid: Int32) -> ConnectionOwner {
            ConnectionOwner.resolve(pid: pid, in: byPid, runningApp: { _ in nil }, responsible: { _ in nil }, signature: { signatures[$0] })
        }
        XCTAssertNotNil(owner(810).groupIdentity)
        XCTAssertNil(owner(811).groupIdentity)
    }

    /// What a pid runs now, by the answers given; the rest cannot be read.
    private func running(executable: @escaping @Sendable (Int32) -> String? = { _ in nil },
                         commandName: @escaping @Sendable (Int32) -> String? = { _ in nil }) -> RunningProcesses {
        RunningProcesses(executable: executable, commandName: commandName, started: { _ in nil }, programVersion: { _ in nil }, codeHash: { _ in nil })
    }

    /// A process that replaces itself with another program keeps its pid: the connections it
    /// opens next are the new program's. One whose path cannot be read is left as it is.
    func testAnOwnerIsReadAgainWhenItsPidRunsAnotherExecutable() {
        let owners: [Int32: ConnectionOwner] = [1: ConnectionOwner(processName: "a", path: "/x/a"), 2: ConnectionOwner(processName: "b", path: "/x/b"),
                                                3: ConnectionOwner(processName: "c", path: "/x/c")]
        let running: [Int32: String] = [1: "/x/new", 2: "/x/b", 4: "/x/d"]
        XCTAssertEqual(ConnectionOwner.unresolved(opened: [1, 2, 3, 4], known: owners, running: self.running(executable: { running[$0] })), [1, 4])
    }

    /// A program whose file is gone has no path, and neither has a tool upgraded in place or a
    /// process that has exited: the kernel's name for it tells them apart.
    func testAnOwnerIsReadAgainWhenItsPidRunsAProgramWhoseFileIsGone() {
        let owners: [Int32: ConnectionOwner] = [
            1: ConnectionOwner(processName: "job.sh", path: "/bin/bash"),
            2: ConnectionOwner(processName: "tool", path: "/x/tool"),
            3: ConnectionOwner(processName: "exited", path: "/x/exited"),
            4: ConnectionOwner(processName: "read with no path"),
            5: ConnectionOwner(processName: "long", path: "/x/a-very-long-executable-name"),
        ]
        let names: [Int32: String] = [1: "dropper", 2: "tool", 4: "dropper", 5: "a-very-long-exec"]
        XCTAssertEqual(ConnectionOwner.unresolved(opened: [1, 2, 3, 4, 5], known: owners, running: running(commandName: { names[$0] })), [1])
    }

    /// A host's answer is shown on every connection to that host, so the model is told about
    /// the host: what it hears of this connection's owner it would say of theirs.
    func testAHostIsExplainedWithoutTheProgramThatConnected() throws {
        let team = CodeSignature(signer: .developerID(name: "Acme"), teamIdentifier: "ABCDE12345")
        let owner = ConnectionOwner(processName: "job.py", path: "/opt/python3", interpreter: "python3", app: AppBundle(path: "/Applications/Slack.app"),
                                    signature: team, interpreterSignature: team, appSignature: CodeSignature(signer: .developerID(name: "Slack"), teamIdentifier: "BQR82RBBHL"))
        let facts = LiveConnection(connection: connection(1, "1.1.1.1"), owner: owner, isNew: false).facts(now: t0)
        let told = Set(facts.filter(\.inPrompt).map(\.name))
        for name in ["Process", "Runs with", "App", "Signed by", "Team", "Interpreter signed by", "Interpreter team", "App signed by", "App team", "Runs as"] {
            XCTAssertTrue(facts.contains { $0.name == name }, "the panel shows \(name)")
            XCTAssertFalse(told.contains(name), "the model is not told \(name)")
        }
        XCTAssertTrue(told.contains("Reach"), "\(told)")
    }

    /// Nor is it told what is true of this connection alone: its protocol and state, when it
    /// opened, and why the sniffer found no name for it.
    func testAHostIsExplainedWithoutTheConnectionsOwnFacts() {
        for preExisting in [false, true] {
            var opened = connection(1, "1.1.1.1")
            opened.preExisting = preExisting
            let facts = LiveConnection(connection: opened, owner: ConnectionOwner(processName: "tool"), isNew: false, outcome: .unnamed(.timeout)).facts(now: t0)
            for name in ["Protocol", "Since", "No name"] {
                XCTAssertEqual(facts.filter { $0.name == name }.map(\.inPrompt), [false], "the panel shows \(name), and the model is not told")
            }
        }
    }

    /// A socket keeps the user that created it, and another user's process can hold it: a
    /// login session's daemon runs as the user, on a socket root's listener accepted.
    func testRunsAsIsTheProcesssUserNotTheSockets() {
        var accepted = connection(700, "203.0.113.5")
        accepted.uid = 0
        let session = ProcessEntry(pid: 700, parentPid: 1, uid: 501, name: "sshd-session", path: "/usr/libexec/sshd-session", started: t0)
        let owner = ConnectionOwner.resolve(pid: 700, in: [700: session], runningApp: { _ in nil }, responsible: { _ in nil }, signature: { _ in nil })
        func runsAs(_ owner: ConnectionOwner) -> String? {
            LiveConnection(connection: accepted, owner: owner, isNew: false).facts(now: t0).first { $0.name == "Runs as" }?.value
        }
        XCTAssertEqual(runsAs(owner), Fact.runsAs(501).value)
        XCTAssertEqual(runsAs(.unknown), Fact.runsAs(0).value, "the socket's, for a process that could not be read")
    }

    /// A process that set its own title is asked about, from its Network row, by the key its
    /// Processes row gives: the program alone. The row keeps the title.
    func testATitledProgramsConnectionsAreExplainedByItsProgram() throws {
        let title = "postgres: appuser payroll_prod db01.corp.example.com(54321) idle"
        let entry = ProcessEntry(pid: 700, parentPid: 1, uid: 501, name: "postgres", path: "/opt/pg/bin/postgres", arguments: [title, ""], started: t0)
        let owner = ConnectionOwner.resolve(pid: 700, in: [700: entry], runningApp: { _ in nil }, responsible: { _ in nil }, signature: { _ in nil })
        XCTAssertEqual(owner.processName, title)
        let group = try XCTUnwrap(NetworkSnapshot(connections: [LiveConnection(connection: connection(700, "203.0.113.5"), owner: owner, isNew: false)], takenAt: t0).groups.first)
        XCTAssertEqual(group.name, title, "the row keeps the title")
        XCTAssertEqual(group.explainKey, "postgres")
        let processes = ProcessSnapshot.build(entries: [entry.named(signature: nil)], previous: nil, signature: { _ in nil }, responsible: { _ in nil }, takenAt: t0)
        XCTAssertEqual(group.explainKey, processes.item(pid: 700)?.explainKey, "one answer for both tabs")
        let sent = Prompt.build(instructions: "x", request: ExplainRequest(kind: .process, key: group.explainKey, facts: group.facts(gone: false)), redactor: .addressesOnly)
        for word in ["appuser", "payroll_prod", "db01", "idle"] { XCTAssertFalse(sent.contains(word), sent) }

        // A program with no title, and an app, are asked about by the row's name as before.
        let curl = ConnectionOwner(processName: "curl")
        let slack = ConnectionOwner(processName: "Slack Helper", app: AppBundle(path: "/Applications/Slack.app"))
        for owner in [curl, slack] {
            let group = try XCTUnwrap(NetworkSnapshot(connections: [LiveConnection(connection: connection(1, "203.0.113.5"), owner: owner, isNew: false)], takenAt: t0).groups.first)
            XCTAssertEqual(group.explainKey, group.name)
        }
    }

    /// An answer is kept for the host and shown on connections either way: what an outbound
    /// row says of its direction stays in the panel.
    func testAnOutboundConnectionKeepsItsDirectionFromTheModel() {
        let names: [NameOutcome?] = [nil] + [ConnectionName.Kind.destination, .relay, .hidden].map {
            .named(ConnectionName(name: "example.com", source: .sni, kind: $0))
        }
        for outcome in names {
            let row = LiveConnection(connection: connection(100, "203.0.113.5"), owner: ConnectionOwner(processName: "tool"), isNew: true, outcome: outcome)
            let facts = row.facts(now: t0)
            for claim in ["Destination", "First contact"] {
                XCTAssertEqual(facts.filter { $0.name == claim }.map(\.inPrompt), [false], "\(claim) with \(String(describing: outcome))")
            }
        }
    }

    /// The peer came to this Mac: it is no destination, and no first contact of this Mac's.
    func testAnInboundConnectionReadsAsInbound() throws {
        var accepted = connection(100, "203.0.113.5", port: 51514)
        accepted.localPort = 22
        accepted.direction = .inbound
        let owner = ConnectionOwner(processName: "sshd")
        let row = LiveConnection(connection: accepted, owner: owner, isNew: false)
        let facts = row.facts(now: t0)
        let values = Dictionary(facts.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(values["From"], "203.0.113.5:51514")
        XCTAssertEqual(values["To port"], "22")
        XCTAssertNil(values["Destination"], "the model is not told the peer is where this Mac went")
        XCTAssertNil(values["First contact"])
        XCTAssertTrue(Set(facts.filter(\.inPrompt).map(\.name)).isDisjoint(with: ["From", "To port"]),
                      "an answer is kept for the host and shown on connections either way")

        let out = LiveConnection(connection: connection(100, "17.1.1.1"), owner: owner, isNew: false)
        let group = ConnectionGroup(id: "sshd", name: "sshd", connections: [row, out, LiveConnection(connection: connection(100, "192.168.1.9", scope: .local), owner: owner, isNew: false)])
        XCTAssertEqual(group.reachSummary, ["1 to the internet", "1 from the internet", "1 on this network"])
    }

    /// With nothing to say which side called, a row claims neither, and is no first contact.
    func testAConnectionNothingProvesClaimsNoDirection() throws {
        let owner = ConnectionOwner(processName: "tool")
        let row = LiveConnection(connection: connection(100, "203.0.113.5", direction: .unknown), owner: owner, isNew: false)
        let facts = row.facts(now: t0)
        let values = Dictionary(facts.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(values["Peer"], "203.0.113.5:443")
        XCTAssertEqual(values["Local port"], "50000")
        for claim in ["Destination", "From", "To port", "First contact"] { XCTAssertNil(values[claim], claim) }
        XCTAssertFalse(Set(facts.filter(\.inPrompt).map(\.name)).contains("Peer"))

        let group = ConnectionGroup(id: "tool", name: "tool", connections: [
            row, LiveConnection(connection: connection(100, "17.1.1.1"), owner: owner, isNew: false),
            LiveConnection(connection: connection(100, "192.168.1.9", scope: .local, direction: .unknown), owner: owner, isNew: false),
        ])
        XCTAssertEqual(group.reachSummary, ["1 to the internet", "1 with the internet", "1 on this network"])
    }

    /// The SYN's event can arrive after the row: it settles the row and counts as first contact.
    func testASeenOpeningSettlesARowAlreadyShown() throws {
        var snapshot = NetworkSnapshot(connections: [
            LiveConnection(connection: connection(100, "203.0.113.5", direction: .unknown), owner: ConnectionOwner(processName: "tool"), isNew: false),
        ], takenAt: t0)
        let id = try XCTUnwrap(snapshot.connections.first?.id)
        XCTAssertTrue(snapshot.confirmOutbound(id: id, isNew: true))
        XCTAssertEqual(snapshot.connections.first?.connection.direction, .outbound)
        XCTAssertEqual(snapshot.connections.first?.isNew, true)
        XCTAssertFalse(snapshot.confirmOutbound(id: "other", isNew: true))
    }

    private final class Gate: @unchecked Sendable {
        struct NotReached: Error {}
        private let lock = NSLock()
        private let opened = DispatchSemaphore(value: 0)
        private var reached = false

        func hold() {
            let first = lock.withLock { () -> Bool in
                defer { reached = true }
                return !reached
            }
            if first { opened.wait() }
        }

        /// Returns once something has reached the gate, without holding the main actor.
        func waitUntilReached() async throws {
            let deadline = Date().addingTimeInterval(10)
            while !lock.withLock({ reached }) {
                guard Date() < deadline else { throw NotReached() }
                try await Task.sleep(for: .milliseconds(1))
            }
        }

        func open() { opened.signal() }
    }

    /// The processes and sockets a reading finds. A test can end processes while the reading
    /// resolves owners. Pids from 9,000,000 up are ones no process can have, so the real calls
    /// behind a reading find nothing of their own for them.
    private final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var processes: [Int32: ProcessEntry]
        private var unreadable: Bool
        private var sockets: [SocketEntry] = []
        private var reads: [Int32] = []
        private var endingWhenTaken: [Int32: [Int32]] = [:]
        private var endingAfterRead: [Int32] = []
        private var tableGate: Gate?
        private var tableReads = 0
        private var tablesBeingRead = 0
        private var mostTablesAtOnce = 0
        private var codeHashes: [Int32: Data] = [:]
        private var programVersions: [Int32: Int32] = [:]

        init(_ processes: [ProcessEntry], unreadable: Bool = false) {
            self.processes = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
            self.unreadable = unreadable
        }

        func start(_ entries: [ProcessEntry]) { lock.withLock { entries.forEach { processes[$0.pid] = $0 } } }

        /// A process replaces itself with the program of `entry`, which the kernel numbers anew.
        func replaceItself(_ entry: ProcessEntry) {
            lock.withLock {
                processes[entry.pid] = entry
                programVersions[entry.pid, default: 1] += 1
            }
        }

        /// The process table can be read from now on.
        func becomeReadable() { lock.withLock { unreadable = false } }

        /// The hash of the code the kernel holds for a process.
        func setCodeHash(_ hash: Data, of pid: Int32) { lock.withLock { codeHashes[pid] = hash } }

        func codeHash(of pid: Int32) -> Data? { lock.withLock { codeHashes[pid] } }

        func endWhenTaken(_ pid: Int32, ending pids: [Int32]) { lock.withLock { endingWhenTaken[pid] = pids } }

        func endAfterNextRead(_ pids: [Int32]) { lock.withLock { endingAfterRead = pids } }

        func processesRead() {
            lock.withLock {
                endingAfterRead.forEach { processes[$0] = nil }
                endingAfterRead = []
            }
        }

        var table: [SocketEntry] {
            get { lock.withLock { sockets } }
            set { lock.withLock { sockets = newValue } }
        }

        func holdNextTable(at gate: Gate) { lock.withLock { tableGate = gate } }

        func readTable() -> [SocketEntry] {
            let (table, gate) = lock.withLock { () -> ([SocketEntry], Gate?) in
                tableReads += 1
                tablesBeingRead += 1
                mostTablesAtOnce = max(mostTablesAtOnce, tablesBeingRead)
                defer { tableGate = nil }
                return (sockets, tableGate)
            }
            gate?.hold()
            lock.withLock { tablesBeingRead -= 1 }
            return table
        }

        var tableReadings: (count: Int, mostAtOnce: Int) { lock.withLock { (tableReads, mostTablesAtOnce) } }

        var readPids: [Int32] { lock.withLock { reads } }

        func records() -> ProcessRecords? {
            let records: [Int32: ProcessEntry]? = lock.withLock {
                if unreadable { return nil }
                defer { for pid in processes.keys { endingWhenTaken[pid]?.forEach { processes[$0] = nil } } }
                return processes
            }
            guard let records else { return nil }
            return ProcessRecords { pids in
                defer { self.processesRead() }
                return ProcessTable.lines(of: pids, in: records, parent: \.parentPid, entry: self.entry, responsible: { _ in nil })
            }
        }

        func entry(_ record: ProcessEntry) -> ProcessEntry? {
            lock.withLock {
                reads.append(record.pid)
                guard processes[record.pid] == nil else { return record }
                var exited = record
                exited.path = nil
                return exited
            }
        }

        func end(_ pids: [Int32]) { lock.withLock { pids.forEach { processes[$0] = nil } } }

        /// What each pid runs now, by this world's processes: one with no path is a program
        /// whose file is gone, named as the kernel names it.
        var running: RunningProcesses {
            RunningProcesses(executable: { pid in self.lock.withLock { self.processes[pid]?.path } },
                             commandName: { pid in self.lock.withLock { self.processes[pid]?.name } },
                             started: { pid in self.lock.withLock { self.processes[pid]?.started } },
                             programVersion: { pid in self.lock.withLock { self.processes[pid] == nil ? nil : self.programVersions[pid, default: 1] } },
                             codeHash: { pid in self.codeHash(of: pid) })
        }
    }

    /// The observer's sniffer has no interface to capture on, so one that is started opens
    /// nothing.
    @MainActor
    private func observer(in world: World, database: AppDatabase? = nil, signature: @escaping @Sendable (String) -> CodeSignature? = { _ in nil },
                          executable: (@Sendable (Int32, String, RunningCode.State?) -> SignatureCache.ProcessReading)? = nil) throws -> NetworkObserver {
        let database = try database ?? AppDatabase.inMemory()
        return NetworkObserver(store: ConnectionStore(database: database), rules: try RuleStore(database: database),
                               settings: try AppSettings(store: SettingsStore(database: database)),
                               socketTable: { world.readTable() },
                               processRecords: { world.records() },
                               running: world.running, signature: signature,
                               executable: executable ?? { _, path, _ in SignatureCache.ProcessReading(signature: signature(path)) },
                               sniffer: { onEvents, onStatus in
                                   Sniffer(open: { _ in throw CocoaError(.fileNoSuchFile) }, host: Sniffer.Host(primaryInterface: { nil }),
                                           onEvents: onEvents, onStatus: onStatus)
                               })
    }

    private func socket(_ pid: Int32, localPort: UInt16, remote: String = "17.1.1.1") -> SocketEntry {
        SocketEntry(proto: .tcp, isIPv6: false, localAddress: "192.168.1.5", localPort: localPort, remoteAddress: remote, remotePort: 443,
                    tcpState: SocketEntry.tcpEstablished, pid: pid, effectivePid: 0, uid: 501)
    }

    /// A failed reading leaves the last list on screen, which says it is an older one until a
    /// reading succeeds. A history write that failed says nothing of the list.
    @MainActor
    func testAListLeftByAFailedReadingSaysItIsAnOlderOne() async throws {
        let fails = OSAllocatedUnfairLock(initialState: true)
        let sockets = OSAllocatedUnfairLock(initialState: [SocketEntry]())
        let database = try AppDatabase.inMemory()
        let observer = NetworkObserver(store: ConnectionStore(database: database), rules: try RuleStore(database: database),
                                       settings: try AppSettings(store: SettingsStore(database: database)),
                                       socketTable: {
                                           if fails.withLock({ $0 }) { throw SocketTable.ReadError.sysctl(name: "net.inet.tcp.pcblist_n", errno: ENOMEM) }
                                           return sockets.withLock { $0 }
                                       })
        await observer.poll()
        XCTAssertNotNil(observer.error)
        XCTAssertNil(observer.staleNotice, "no list to speak of")

        fails.withLock { $0 = false }
        await observer.poll()
        let read = try XCTUnwrap(observer.snapshot?.takenAt)
        XCTAssertNil(observer.error)
        XCTAssertNil(observer.staleNotice)

        fails.withLock { $0 = true }
        await observer.poll()
        XCTAssertEqual(observer.snapshot?.takenAt, read, "the older list stays")
        XCTAssertEqual(observer.staleNotice, "The connections could not be read, so this list is from \(read.formatted(date: .omitted, time: .standard)). "
            + "The socket table (net.inet.tcp.pcblist_n) could not be read: Cannot allocate memory.")

        fails.withLock { $0 = false }
        try await database.writer.write { try $0.execute(sql: "DROP TABLE connection") }
        let opened = socket(getpid(), localPort: 50000)
        sockets.withLock { $0 = [opened] }
        await observer.poll()
        XCTAssertEqual(observer.snapshot?.connections.count, 1, "the list is current")
        XCTAssertNil(observer.error, "the reading did not fail")
        XCTAssertEqual(observer.historyError?.contains("connection"), true, "what did is said apart")
        XCTAssertNil(observer.staleNotice)
    }

    @MainActor
    func testAReadingReadsOnlyNewOwnersAndTheirLines() async throws {
        let me = getpid()
        let world = World([
            entry(me, 9_000_002, try XCTUnwrap(ProcessTable.pidPath(me))),
            entry(9_000_002, 1, "/Applications/Slack.app/Contents/MacOS/Slack"),
            entry(9_000_003, 1, "/x/bystander"),
        ])
        let observer = try observer(in: world)
        world.table = [socket(me, localPort: 40000)]
        await observer.poll()
        XCTAssertEqual(world.readPids.sorted(), [me, 9_000_002], "the owner and its line, each once")

        world.table = [socket(me, localPort: 40000), socket(me, localPort: 40001)]
        await observer.poll()
        XCTAssertEqual(world.readPids.sorted(), [me, 9_000_002], "a known owner still running the same program is not read again")
    }

    @MainActor
    func testOwnersKeepTheirLinesWhenTheyExitWhileTheReadingResolvesThem() async throws {
        let line = [
            entry(9_000_011, 9_000_012, "/x/helper-a"), entry(9_000_012, 1, "/Applications/Slack.app/Contents/MacOS/Slack"),
            entry(9_000_021, 9_000_022, "/x/helper-b"), entry(9_000_022, 1, "/Applications/Zoom.app/Contents/MacOS/Zoom"),
        ]
        let world = World(line)
        let observer = try observer(in: world, signature: { _ in world.end(line.map(\.pid)); return nil })
        world.table = [socket(9_000_011, localPort: 40000), socket(9_000_021, localPort: 40001)]
        await observer.poll()
        let owners = Dictionary((observer.snapshot?.connections ?? []).map { ($0.connection.pid, $0.owner) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(owners[9_000_011]?.processName, "helper-a")
        XCTAssertEqual(owners[9_000_011]?.app?.name, "Slack")
        XCTAssertEqual(owners[9_000_021]?.processName, "helper-b")
        XCTAssertEqual(owners[9_000_021]?.app?.name, "Zoom")
    }

    @MainActor
    func testAHelperWhoseParentExitsAsItIsReadKeepsItsApp() async throws {
        let world = World([
            entry(9_000_041, 9_000_042, "/x/helper"), entry(9_000_042, 9_000_043, "/x/launcher"),
            entry(9_000_043, 1, "/Applications/Slack.app/Contents/MacOS/Slack"),
        ])
        world.endWhenTaken(9_000_041, ending: [9_000_042])
        let observer = try observer(in: world)
        world.table = [socket(9_000_041, localPort: 40000)]
        await observer.poll()
        let owner = try XCTUnwrap(observer.snapshot?.connections.first?.owner)
        XCTAssertEqual(owner.processName, "helper")
        XCTAssertEqual(owner.app?.name, "Slack")
    }

    @MainActor
    func testAnOwnerThatStartedAnotherProgramIsReadWithTheTable() async throws {
        let me = getpid()
        let path = try XCTUnwrap(ProcessTable.pidPath(me))
        let world = World([entry(me, 1, "/x/before-exec")])
        let observer = try observer(in: world)
        world.table = [socket(me, localPort: 40000)]
        await observer.poll()
        XCTAssertEqual(observer.snapshot?.connections.first?.owner.path, "/x/before-exec")

        world.start([entry(me, 1, path), entry(9_000_051, 1, "/x/newcomer")])
        world.endAfterNextRead([me])
        world.table = [socket(me, localPort: 40000), socket(me, localPort: 40001), socket(9_000_051, localPort: 40002)]
        await observer.poll()
        XCTAssertEqual(observer.snapshot?.connections.first { $0.connection.localPort == 40001 }?.owner.path, path)
    }

    /// A program whose file is gone has no path: the kernel's name for the process says it is
    /// not the program its owner was read as.
    @MainActor
    func testAnOwnerThatStartedAProgramWhoseFileIsGoneIsReadAgain() async throws {
        let world = World([entry(9_000_071, 1, "/bin/bash")])
        let observer = try observer(in: world)
        world.table = [socket(9_000_071, localPort: 40000)]
        await observer.poll()
        XCTAssertEqual(observer.snapshot?.connections.first?.owner.processName, "bash")

        world.start([ProcessEntry(pid: 9_000_071, parentPid: 1, uid: 501, name: "dropper", path: nil, started: t0)])
        world.table = [socket(9_000_071, localPort: 40000), socket(9_000_071, localPort: 40001)]
        await observer.poll()
        let owners = Dictionary((observer.snapshot?.connections ?? []).map { ($0.connection.localPort, $0.owner) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(owners[40001]?.processName, "dropper", "the connection it opens next is the new program's")
        XCTAssertEqual(owners[40000]?.processName, "bash", "the one it had keeps who opened it")
    }

    @MainActor
    private func ownersByLocalPort(_ observer: NetworkObserver) -> [UInt16: ConnectionOwner] {
        Dictionary((observer.snapshot?.connections ?? []).map { ($0.connection.localPort, $0.owner) }, uniquingKeysWith: { a, _ in a })
    }

    /// A pid is given again once its process is gone, and the next process can run the same
    /// program for another app: when it started tells the two apart.
    @MainActor
    func testAnOwnerIsReadAgainWhenItsPidIsAnotherProcessRunningTheSameProgram() async throws {
        let world = World([entry(9_000_081, 9_000_082, "/x/helper"), entry(9_000_082, 1, "/Applications/Slack.app/Contents/MacOS/Slack")])
        let observer = try observer(in: world)
        world.table = [socket(9_000_081, localPort: 40000)]
        await observer.poll()
        XCTAssertEqual(ownersByLocalPort(observer)[40000]?.app?.name, "Slack")

        var next = entry(9_000_081, 9_000_083, "/x/helper")
        next.started = t0 + 60
        world.start([next, entry(9_000_083, 1, "/Applications/Zoom.app/Contents/MacOS/Zoom")])
        world.table = [socket(9_000_081, localPort: 40000), socket(9_000_081, localPort: 40001)]
        await observer.poll()
        XCTAssertEqual(ownersByLocalPort(observer)[40001]?.app?.name, "Zoom", "the later process's connection is its own app's")
        XCTAssertEqual(ownersByLocalPort(observer)[40000]?.app?.name, "Slack", "the earlier one's keeps who opened it")
    }

    /// A process that replaces itself can keep its executable, as a shell that goes on to run
    /// another script does: the kernel's number for its program tells that it started again.
    @MainActor
    func testAnOwnerIsReadAgainWhenItsPidRunsAnotherScriptWithTheSameExecutable() async throws {
        let world = World([listed(9_000_091, 1, "/bin/bash", ["/bin/bash", "/x/a.sh"])])
        let observer = try observer(in: world)
        world.table = [socket(9_000_091, localPort: 40000)]
        await observer.poll()
        XCTAssertEqual(ownersByLocalPort(observer)[40000]?.processName, "a.sh")

        world.replaceItself(listed(9_000_091, 1, "/bin/bash", ["/bin/bash", "/x/b.sh"]))
        world.table = [socket(9_000_091, localPort: 40000), socket(9_000_091, localPort: 40001)]
        await observer.poll()
        XCTAssertEqual(ownersByLocalPort(observer)[40001]?.processName, "b.sh", "the connection it opens next is the new script's")
        XCTAssertEqual(ownersByLocalPort(observer)[40000]?.processName, "a.sh")
    }

    /// A process that sets its own title rewrites its command line and runs what it ran: its
    /// connections stay its row's, under the name they were first read with.
    @MainActor
    func testAnOwnerWhoseProcessOnlyChangedItsTitleIsNotReadAgain() async throws {
        let pid: Int32 = 9_000_141
        let world = World([listed(pid, 1, "/opt/pg/bin/postgres", ["/opt/pg/bin/postgres", "-D", "/data"])])
        let observer = try observer(in: world)
        world.table = [socket(pid, localPort: 40000)]
        await observer.poll()
        for (port, title) in [(UInt16(40001), "postgres: appuser payroll idle"), (40002, "postgres: appuser payroll SELECT")] {
            world.start([listed(pid, 1, "/opt/pg/bin/postgres", [title, ""])])
            world.table.append(socket(pid, localPort: port))
            await observer.poll()
        }
        XCTAssertEqual(observer.snapshot?.groups.map(\.name), ["postgres"], "one row")
        XCTAssertEqual(world.readPids, [pid], "read once")
    }

    /// A script that sets its own title rewrites its command line and goes on running. The
    /// line then names no script, or names as one the first of the process's environment,
    /// which the kernel gives after a title cut to the line's length. Its connections stay
    /// its row's, under the script's name and identity, and so does what history keeps.
    @MainActor
    func testAScriptThatSetsItsTitleKeepsItsNameAndIdentity() async throws {
        let pid: Int32 = 9_000_151
        for titled in [["app worker", ""], ["my-server", ""], ["my-upload-s", "AAA_TOKEN=s3cret"]] {
            let database = try AppDatabase.inMemory()
            let world = World([listed(pid, 1, "/opt/bin/node", ["/opt/bin/node", "/x/app.js"])])
            let observer = try observer(in: world, database: database)
            world.table = [socket(pid, localPort: 40000)]
            await observer.poll()
            world.start([listed(pid, 1, "/opt/bin/node", titled)])
            world.table.append(socket(pid, localPort: 40001))
            await observer.poll()
            let owners = ownersByLocalPort(observer)
            XCTAssertEqual(owners[40000]?.processName, "app.js")
            XCTAssertEqual(owners[40000]?.identity?.text, "script:/x/app.js")
            XCTAssertEqual(owners[40001], owners[40000], "\(titled)")
            XCTAssertEqual(world.readPids, [pid], "read once: \(titled)")
            XCTAssertEqual(try ConnectionStore(database: database).history(remoteAddress: "17.1.1.1").map(\.processName), ["app.js", "app.js"], "\(titled)")
        }
    }

    /// What the kernel says of a process that goes on running its program is the same from
    /// one reading to the next: its start time, the number of its program and the hash of its
    /// code.
    @MainActor
    func testTheKernelsAnswersForAProcessStillRunningItsProgramDoNotReadItAgain() async throws {
        let me = getpid()
        let path = try XCTUnwrap(ProcessTable.pidPath(me))
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let world = World([])
        let database = try AppDatabase.inMemory()
        let observer = NetworkObserver(store: ConnectionStore(database: database), rules: try RuleStore(database: database),
                                       settings: try AppSettings(store: SettingsStore(database: database)),
                                       socketTable: { world.readTable() },
                                       signature: { file in
                                           if file == path { reads.withLock { $0 += 1 } }
                                           return nil
                                       })
        world.table = [socket(me, localPort: 40000)]
        await observer.poll()
        let first = reads.withLock { $0 }
        XCTAssertGreaterThan(first, 0, "this process's own file is read for its owner")
        XCTAssertNotNil(observer.snapshot?.connections.first?.owner.started)
        XCTAssertNotNil(observer.snapshot?.connections.first?.owner.programVersion)

        world.table.append(socket(me, localPort: 40001))
        await observer.poll()
        XCTAssertEqual(observer.snapshot?.connections.count, 2)
        XCTAssertEqual(reads.withLock { $0 }, first, "and not again for its next connection")
    }

    /// On this machine: a script under Apple's perl sets its title, then replaces itself with
    /// perl running another script. The kernel keeps its number for the program through the
    /// first and changes it at the second, so the script keeps its name until it is another.
    @MainActor
    func testARunningScriptKeepsItsNameThroughATitleAndIsReadAgainWhenItStartsAnother() async throws {
        let perl = "/usr/bin/perl"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: perl), "no perl here")
        let folder = FileManager.default.temporaryDirectory.appending(path: "tattle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appending(path: "first.pl"), second = folder.appending(path: "second.pl")
        try Data("$| = 1; print \"1\\n\"; <STDIN>; $0 = 'backup-agent'; print \"2\\n\"; <STDIN>; exec $^X, '\(second.path)';\n".utf8).write(to: first)
        try Data("$| = 1; print \"3\\n\"; <STDIN>;\n".utf8).write(to: second)
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: perl)
        process.arguments = [first.path]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer { process.terminate() }
        let pid = process.processIdentifier

        let world = World([])
        let database = try AppDatabase.inMemory()
        let observer = NetworkObserver(store: ConnectionStore(database: database), rules: try RuleStore(database: database),
                                       settings: try AppSettings(store: SettingsStore(database: database)), socketTable: { world.readTable() })
        // Each step waits for the script's next line, then shows a connection of its process.
        for (step, port) in [UInt16(40000), 40001, 40002].enumerated() {
            if step > 0 { input.fileHandleForWriting.write(Data("go\n".utf8)) }
            XCTAssertEqual(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self), "\(step + 1)\n")
            world.table.append(socket(pid, localPort: port))
            await observer.poll()
        }
        let owners = ownersByLocalPort(observer)
        XCTAssertEqual(owners[40000]?.processName, "first.pl")
        XCTAssertEqual(owners[40000]?.identity?.text, "script:" + first.resolvingSymlinksInPath().path)
        XCTAssertEqual(owners[40001], owners[40000], "the title it set is no name of its row's")
        XCTAssertEqual(owners[40002]?.processName, "second.pl", "the connection it opens next is the new script's")
        XCTAssertNotEqual(owners[40002]?.programVersion, owners[40000]?.programVersion)
    }

    /// A file replaced at its path and started again by the process that ran it keeps the pid,
    /// the path and the command line: the kernel's hash of the code it runs tells.
    @MainActor
    func testAnOwnerIsReadAgainWhenItsPidRunsAnotherFileFromTheSamePath() async throws {
        let pid: Int32 = 9_000_101
        let world = World([listed(pid, 1, "/x/tool", ["/x/tool"])])
        world.setCodeHash(Data([1]), of: pid)
        let observer = try observer(in: world, signature: { _ in
            CodeSignature(signer: .developerID(name: world.codeHash(of: pid) == Data([1]) ? "First" : "Second"))
        })
        world.table = [socket(pid, localPort: 40000)]
        await observer.poll()
        XCTAssertEqual(ownersByLocalPort(observer)[40000]?.signature?.summary, "First")

        world.setCodeHash(Data([2]), of: pid)
        world.table = [socket(pid, localPort: 40000), socket(pid, localPort: 40001)]
        await observer.poll()
        XCTAssertEqual(ownersByLocalPort(observer)[40001]?.signature?.summary, "Second", "the connection it opens next is the new file's")
        XCTAssertEqual(ownersByLocalPort(observer)[40000]?.signature?.summary, "First")
    }

    @MainActor
    func testAnOwnerTheKernelWillNotReadIsUnknownNotExited() async throws {
        let world = World([], unreadable: true)
        let observer = try observer(in: world)
        world.table = [socket(9_000_031, localPort: 40000)]
        await observer.poll()
        XCTAssertEqual(observer.snapshot?.connections.first?.owner, .unknown)
    }

    /// A process table that could not be read once is read at the next reading, for the
    /// connections already listed: nothing else would name them while they stay open.
    @MainActor
    func testAnOwnerTheKernelWouldNotReadIsReadAtTheNextReading() async throws {
        let database = try AppDatabase.inMemory()
        let world = World([entry(9_000_111, 1, "/x/tool")], unreadable: true)
        let observer = try observer(in: world, database: database)
        world.table = [socket(9_000_111, localPort: 40000)]
        await observer.poll()
        XCTAssertEqual(observer.snapshot?.connections.first?.owner, .unknown)

        world.becomeReadable()
        await observer.poll()
        XCTAssertEqual(observer.snapshot?.connections.first?.owner.processName, "tool", "the same table, with no new connection")
        let history = try ConnectionStore(database: database).history(remoteAddress: "17.1.1.1")
        XCTAssertEqual(history.map(\.processName), ["tool"], "and its history row")
    }

    /// Each history write stands alone: one that fails is said, and the reading's other
    /// connections are still opened and closed in history.
    /// An owner the process table could not be read for is read at every reading, and each
    /// fails while the table cannot be read: the log says so when that starts, and again only
    /// after the table has been read in between.
    @MainActor
    func testAProcessTableThatStaysUnreadableIsLoggedOnce() async throws {
        let unreadable = OSAllocatedUnfairLock(initialState: true)
        let reports = OSAllocatedUnfairLock(initialState: 0)
        let (first, second) = (socket(9_000_091, localPort: 40000), socket(9_000_092, localPort: 40001))
        let sockets = OSAllocatedUnfairLock(initialState: [first])
        let database = try AppDatabase.inMemory()
        let observer = NetworkObserver(store: ConnectionStore(database: database), rules: try RuleStore(database: database),
                                       settings: try AppSettings(store: SettingsStore(database: database)),
                                       socketTable: { sockets.withLock { $0 } },
                                       processRecords: {
                                           ProcessTable.records(read: {
                                               if unreadable.withLock({ $0 }) { throw ProcessTable.ReadError.sysctl(errno: ENOMEM) }
                                               return []
                                           }, report: { _ in reports.withLock { $0 += 1 } })
                                       })
        for _ in 0..<3 { await observer.poll() }
        XCTAssertEqual(observer.snapshot?.connections.map(\.owner), [.unknown])
        XCTAssertEqual(reports.withLock { $0 }, 1, "three readings failed, in one stretch")

        unreadable.withLock { $0 = false }
        await observer.poll()
        XCTAssertEqual(observer.snapshot?.connections.map(\.owner.processName), ["pid 9000091"], "read, and its process not there")
        unreadable.withLock { $0 = true }
        sockets.withLock { $0.append(second) }
        for _ in 0..<2 { await observer.poll() }
        XCTAssertEqual(reports.withLock { $0 }, 2, "it failed again after it was read")
        // Left as read, for whatever reads the table next in this process.
        unreadable.withLock { $0 = false }
        await observer.poll()
    }

    @MainActor
    func testAHistoryWriteThatFailsLeavesTheReadingsOtherWritesToBeMade() async throws {
        let database = try AppDatabase.inMemory()
        try await database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refused BEFORE INSERT ON connection WHEN NEW.remoteAddress = '17.1.1.9'
                BEGIN SELECT RAISE(ABORT, 'refused'); END
                """)
        }
        let store = ConnectionStore(database: database)
        let world = World([entry(9_000_121, 1, "/x/tool")])
        let observer = try observer(in: world, database: database)
        world.table = [socket(9_000_121, localPort: 40000, remote: "17.1.1.9"), socket(9_000_121, localPort: 40001, remote: "17.1.1.2"),
                       socket(9_000_121, localPort: 40002, remote: "17.1.1.3")]
        await observer.poll()
        XCTAssertEqual(try store.count(), 2, "the two the database took")
        XCTAssertEqual(observer.snapshot?.connections.count, 3, "the list has all three")
        XCTAssertEqual(observer.historyError?.contains("refused"), true, "the failure is said")

        world.table = [socket(9_000_121, localPort: 40003, remote: "17.1.1.9")]
        await observer.poll()
        XCTAssertEqual(try store.history(remoteAddress: "17.1.1.2").map { $0.ended != nil }, [true], "a close after a failed open is still written")
        XCTAssertEqual(try store.history(remoteAddress: "17.1.1.3").map { $0.ended != nil }, [true])

        world.table = []
        await observer.poll()
        XCTAssertNil(observer.historyError, "a reading whose writes all succeed says nothing")
    }

    /// History is read off the main actor: starting returns at once however long the database
    /// takes, as it does with a long history or while another write holds it.
    @MainActor
    func testStartingDoesNotWaitForTheDatabase() throws {
        let database = try AppDatabase.inMemory()
        let observer = try observer(in: World([]), database: database)
        defer { observer.stop() }
        let held = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            try? database.writer.write { _ in
                held.signal()
                Thread.sleep(forTimeInterval: 1)
            }
        }
        held.wait()
        let began = Date()
        observer.start()
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.5, "the database is held for a second")
    }

    /// The first reading still comes after history is read: the rows a previous run left open
    /// are closed before it adds its own, and it knows the addresses reached before.
    @MainActor
    func testTheFirstReadingAfterStartingKnowsWhatHistoryHolds() async throws {
        let database = try AppDatabase.inMemory()
        let store = ConnectionStore(database: database)
        var left = connection(9_000_131, "17.1.1.1")
        (left.firstSeen, left.lastSeen) = (Date() - 60, Date() - 60)
        try store.open(ConnectionRecord(left, processName: "earlier"))
        let world = World([entry(9_000_132, 1, "/x/tool")])
        world.table = [socket(9_000_132, localPort: 50001, remote: "17.1.1.5"), socket(9_000_132, localPort: 50002, remote: "17.1.1.2")]
        let observer = try observer(in: world, database: database)
        defer { observer.stop() }
        // The first reading takes every socket as already open; the second opens these.
        observer.start(every: .milliseconds(5))
        let deadline = Date().addingTimeInterval(10)
        while world.tableReadings.count < 1, Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        world.table += [socket(9_000_132, localPort: 50003), socket(9_000_132, localPort: 50004, remote: "17.1.1.3")]
        while observer.snapshot?.connections.count != 4, Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        let isNew = Dictionary((observer.snapshot?.connections ?? []).map { ($0.connection.localPort, $0.isNew) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(isNew[50003], false, "an address only history holds is no first contact")
        XCTAssertEqual(isNew[50004], true)
        let earlier = try XCTUnwrap(store.history(remoteAddress: "17.1.1.1").first { $0.pid == 9_000_131 })
        XCTAssertNotNil(earlier.ended, "the previous run's open row is closed")
        XCTAssertEqual(try store.history(remoteAddress: "17.1.1.5").map { $0.ended == nil }, [true], "and the first reading's are not")
    }

    @MainActor
    func testReadingsAskedForWhileOneRunsMakeOneMoreAfterIt() async throws {
        let database = try AppDatabase.inMemory()
        let world = World([entry(9_000_061, 1, "/x/first"), entry(9_000_062, 1, "/x/second")])
        let observer = try observer(in: world, database: database)
        let gate = Gate()
        defer { gate.open() }
        world.table = [socket(9_000_061, localPort: 40000)]
        world.holdNextTable(at: gate)
        let first = Task { await observer.poll() }
        try await gate.waitUntilReached()
        world.table = [socket(9_000_062, localPort: 40001)]
        await observer.poll()
        await observer.poll()
        gate.open()
        await first.value
        XCTAssertEqual(world.tableReadings.count, 2, "the readings asked for meanwhile make one more")
        XCTAssertEqual(world.tableReadings.mostAtOnce, 1)
        XCTAssertEqual(observer.snapshot?.connections.map(\.connection.pid), [9_000_062], "the newer table is folded last")
        let older = try ConnectionStore(database: database).history(remoteAddress: "17.1.1.1").first { $0.pid == 9_000_061 }
        XCTAssertNotNil(older?.ended, "the older table was folded, then closed by the newer")
    }

    /// The first reading reads the owner of every connection already open, which takes long
    /// enough for another to open and close meanwhile. A reading asked for then takes the
    /// table at once, and is folded when its turn comes: the connection is in history, with
    /// its owner, as one that opened after Tattle started looking.
    @MainActor
    func testAConnectionThatOpensAndClosesWhileAReadingResolvesOwnersIsInHistory() async throws {
        let database = try AppDatabase.inMemory()
        let store = ConnectionStore(database: database)
        let world = World([entry(9_000_141, 1, "/x/first"), entry(9_000_142, 1, "/x/second")])
        let gate = Gate()
        defer { gate.open() }
        let observer = try observer(in: world, database: database, executable: { _, _, _ in
            gate.hold()
            return SignatureCache.ProcessReading(signature: nil)
        })
        func waitForTableReadings(_ count: Int) async throws {
            let deadline = Date().addingTimeInterval(5)
            while world.tableReadings.count < count, Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        }
        world.table = [socket(9_000_141, localPort: 40000)]
        let first = Task { await observer.poll() }
        try await gate.waitUntilReached()

        // A reading is asked for as the connection's opening is seen, and again later.
        world.table = [socket(9_000_141, localPort: 40000), socket(9_000_142, localPort: 40001, remote: "17.1.1.2")]
        await observer.poll()
        try await waitForTableReadings(2)
        world.end([9_000_142])
        world.table = [socket(9_000_141, localPort: 40000)]
        await observer.poll()
        try await waitForTableReadings(3)
        XCTAssertNil(observer.snapshot, "nothing is shown before the first reading's owners are read")
        gate.open()
        await first.value

        XCTAssertEqual(world.tableReadings.count, 3)
        XCTAssertEqual(world.tableReadings.mostAtOnce, 1)
        XCTAssertEqual(observer.snapshot?.connections.map(\.connection.pid), [9_000_141])
        XCTAssertEqual(observer.snapshot?.connections.map(\.owner.processName), ["first"])
        XCTAssertEqual(try store.history(remoteAddress: "17.1.1.1").map(\.preExisting), [true])
        let short = try XCTUnwrap(try store.history(remoteAddress: "17.1.1.2").first, "the connection that came and went is in history")
        XCTAssertEqual(short.processName, "second", "by the line read with its table")
        XCTAssertFalse(short.preExisting)
        XCTAssertNotNil(short.ended)
    }

    /// A process replaces itself with another program while the first reading reads its
    /// owner, and the new program opens a connection. The reading held for it was taken
    /// before any owner was known, and is folded after the first reading's: its connection
    /// has the owner read with its own table, not the program's the pid ran before.
    @MainActor
    func testAConnectionOfAProgramThatReplacedAnotherWhileOwnersWereResolvedHasItsOwnOwner() async throws {
        let database = try AppDatabase.inMemory()
        let store = ConnectionStore(database: database)
        let pid: Int32 = 9_000_161
        let world = World([entry(pid, 1, "/x/first")])
        let gate = Gate()
        defer { gate.open() }
        let observer = try observer(in: world, database: database, executable: { _, path, _ in
            gate.hold()
            return SignatureCache.ProcessReading(signature: CodeSignature(signer: .developerID(name: path), identifier: path, teamIdentifier: "TEAM000001"))
        })
        world.table = [socket(pid, localPort: 40000)]
        let first = Task { await observer.poll() }
        try await gate.waitUntilReached()

        world.replaceItself(entry(pid, 1, "/x/second"))
        world.table = [socket(pid, localPort: 40000), socket(pid, localPort: 40001, remote: "17.1.1.2")]
        await observer.poll()
        let deadline = Date().addingTimeInterval(5)
        while world.tableReadings.count < 2, Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        gate.open()
        await first.value
        for _ in 0..<2 { await observer.poll() }

        let rows = Dictionary(uniqueKeysWithValues: (observer.snapshot?.connections ?? []).map { ($0.connection.remoteAddress, $0.owner) })
        XCTAssertEqual(rows["17.1.1.1"]?.processName, "first", "the connection the first program opened")
        XCTAssertEqual(rows["17.1.1.2"]?.processName, "second")
        XCTAssertEqual(rows["17.1.1.2"]?.signature?.signer, .developerID(name: "/x/second"))
        XCTAssertEqual(rows["17.1.1.2"]?.identity, CodeIdentity.of(rows["17.1.1.2"]?.signature, path: "/x/second"))
        XCTAssertEqual(try store.history(remoteAddress: "17.1.1.2").map(\.processName), ["second"])
    }

    /// Each reading held for its turn holds a whole table, so only so many are. One asked for
    /// past them is taken once they have been folded, and the last table read is the last folded.
    @MainActor
    func testAReadingAskedForPastThoseHeldIsTakenOnceTheyAreFolded() async throws {
        let world = World([entry(9_000_151, 1, "/x/first"), entry(9_000_152, 1, "/x/second")])
        let gate = Gate()
        defer { gate.open() }
        let observer = try observer(in: world, executable: { _, _, _ in
            gate.hold()
            return SignatureCache.ProcessReading(signature: nil)
        })
        world.table = [socket(9_000_151, localPort: 40000)]
        let first = Task { await observer.poll() }
        try await gate.waitUntilReached()
        let deadline = Date().addingTimeInterval(20)
        for held in 1...NetworkObserver.readingsHeld {
            await observer.poll()
            while world.tableReadings.count < held + 1, Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        }
        XCTAssertEqual(world.tableReadings.count, NetworkObserver.readingsHeld + 1)
        world.table = [socket(9_000_152, localPort: 40001)]
        await observer.poll()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(world.tableReadings.count, NetworkObserver.readingsHeld + 1, "no table is taken while as many are held as may be")
        gate.open()
        await first.value
        XCTAssertEqual(world.tableReadings.count, NetworkObserver.readingsHeld + 2)
        XCTAssertEqual(world.tableReadings.mostAtOnce, 1)
        XCTAssertEqual(observer.snapshot?.connections.map(\.connection.pid), [9_000_152])
    }

    /// The readings held while the first resolves its owners are folded one to a turn of the
    /// main actor: a task that waits for it sees the list after each, not only after the last.
    @MainActor
    func testEachHeldReadingIsFoldedInATurnOfItsOwn() async throws {
        let world = World([entry(9_000_171, 1, "/x/first")])
        let gate = Gate()
        defer { gate.open() }
        let observer = try observer(in: world, executable: { _, _, _ in
            gate.hold()
            return SignatureCache.ProcessReading(signature: nil)
        })
        world.table = [socket(9_000_171, localPort: 40000)]
        let first = Task { await observer.poll() }
        try await gate.waitUntilReached()
        let held = 16
        let deadline = Date().addingTimeInterval(20)
        for taken in 1...held {
            await observer.poll()
            while world.tableReadings.count < taken + 1, Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        }
        XCTAssertEqual(world.tableReadings.count, held + 1)

        let watching = Task { @MainActor () -> Set<Date> in
            var seen: Set<Date> = []
            while !Task.isCancelled {
                if let at = observer.snapshot?.takenAt { seen.insert(at) }
                await Task.yield()
            }
            return seen
        }
        await Task.yield()
        gate.open()
        await first.value
        watching.cancel()
        let seen = await watching.value
        XCTAssertGreaterThan(seen.count, held / 2, "the main actor was given up between the folds")
    }

    /// A reading waits off the main actor for a new pid's owner, and the SYN's event can land
    /// in that gap, before the row and its history exist.
    @MainActor
    func testAnOpeningSeenWhileAReadingResolvesOwnersReachesTheRowAndItsHistory() async throws {
        let database = try AppDatabase.inMemory()
        let store = ConnectionStore(database: database)
        let gate = Gate()
        defer { gate.open() }
        let socket = SocketEntry(proto: .tcp, isIPv6: false, localAddress: "192.168.1.5", localPort: 40000, remoteAddress: "17.1.1.1", remotePort: 443,
                                 tcpState: SocketEntry.tcpEstablished, pid: getpid(), effectivePid: 0, uid: 501)
        // The event comes as the sniffer's do, from a sniffer with no interface to capture on.
        var deliver: (@Sendable ([FlowEvent]) -> Void)?
        let observer = NetworkObserver(store: store, rules: try RuleStore(database: database),
                                       settings: try AppSettings(store: SettingsStore(database: database)),
                                       socketTable: { [socket] }, signature: { _ in gate.hold(); return nil },
                                       sniffer: { onEvents, onStatus in
                                           deliver = onEvents
                                           return Sniffer(open: { _ in throw CocoaError(.fileNoSuchFile) }, host: Sniffer.Host(primaryInterface: { nil }),
                                                          onEvents: onEvents, onStatus: onStatus)
                                       })
        // Starting makes the first reading; none follows on a timer.
        observer.start(every: .seconds(86400))
        defer { observer.stop() }
        try await gate.waitUntilReached()
        XCTAssertNil(observer.snapshot, "the reading is waiting for the owner")
        try XCTUnwrap(deliver)([FlowEvent(key: FlowKey(proto: .tcp, localPort: 40000, remote: IPAddress(bytes: [17, 1, 1, 1]), remotePort: 443), kind: .opened, start: Date().timeIntervalSince1970)])
        let deadline = Date().addingTimeInterval(10)
        while observer.held.openings == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertEqual(observer.held.openings, 1, "the event is taken in while the reading waits")
        gate.open()
        while observer.snapshot == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        let row = try XCTUnwrap(observer.snapshot?.connections.first)
        XCTAssertEqual(row.connection.direction, .outbound)
        XCTAssertTrue(row.isNew, "an address never seen is a first contact")
        XCTAssertEqual(try store.history(remoteAddress: "17.1.1.1").first?.direction, .outbound)
    }

    /// An opening's event can be handled long after its SYN left: the mailbox holds what a
    /// flood delivers faster than it is handled. The connection it settles is the one first
    /// seen around the SYN, which the event's own time tells, not the time it was handled.
    @MainActor
    func testAnOpeningHandledLateSettlesTheRowAlreadyShown() async throws {
        let database = try AppDatabase.inMemory()
        let store = ConnectionStore(database: database)
        // A port below the ephemeral range, so the table alone claims no direction.
        let socket = SocketEntry(proto: .tcp, isIPv6: false, localAddress: "192.168.1.5", localPort: 2000, remoteAddress: "17.1.1.1", remotePort: 443,
                                 tcpState: SocketEntry.tcpEstablished, pid: 9_000_081, effectivePid: 0, uid: 501)
        var deliver: (@Sendable ([FlowEvent]) -> Void)?
        let observer = NetworkObserver(store: store, rules: try RuleStore(database: database),
                                       settings: try AppSettings(store: SettingsStore(database: database)),
                                       socketTable: { [socket] }, processRecords: { nil },
                                       sniffer: { onEvents, onStatus in
                                           deliver = onEvents
                                           return Sniffer(open: { _ in throw CocoaError(.fileNoSuchFile) }, host: Sniffer.Host(primaryInterface: { nil }),
                                                          onEvents: onEvents, onStatus: onStatus)
                                       })
        observer.start(every: .seconds(86400))
        defer { observer.stop() }
        let sent = Date()
        let deadline = sent.addingTimeInterval(20)
        while observer.snapshot == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertEqual(observer.snapshot?.connections.first?.connection.direction, .unknown)

        // Later than the slack an opening is matched to its connection within.
        try await Task.sleep(for: .seconds(ConnectionStore.openedSlack + 0.2))
        try XCTUnwrap(deliver)([FlowEvent(key: FlowKey(proto: .tcp, localPort: 2000, remote: IPAddress(bytes: [17, 1, 1, 1]), remotePort: 443), kind: .opened, start: sent.timeIntervalSince1970)])
        while observer.held.openings == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertEqual(observer.held.openings, 1, "the event was taken in")
        let row = try XCTUnwrap(observer.snapshot?.connections.first)
        XCTAssertEqual(row.connection.direction, .outbound)
        XCTAssertTrue(row.isNew, "an address never reached is a first contact")
        XCTAssertEqual(try store.history(remoteAddress: "17.1.1.1").first?.direction, .outbound)
    }

    /// A raw-IP capture that hands over the packets it was fed.
    private final class FedCapture: CaptureSource, @unchecked Sendable {
        let dataLinkType = PacketCapture.linkRaw
        private let packets = OSAllocatedUnfairLock<[[UInt8]]>(initialState: [])

        func feed(_ fed: [[UInt8]]) { packets.withLock { $0 += fed } }
        func install(_ filter: CaptureFilter) throws {}
        func readPackets(_ handle: (Double, [UInt8]) -> Void) throws {
            for bytes in packets.withLock({ held in defer { held = [] }; return held }) { handle(Date().timeIntervalSince1970, bytes) }
            usleep(2_000)
        }
    }

    /// A Mac at 192.168.1.5 whose socket table and captured packets the test sets: an
    /// observer that reads both as the app's does, with a sniffer of its own on the capture.
    @MainActor
    private final class Wire {
        nonisolated static let me: [UInt8] = [192, 168, 1, 5]
        let capture = FedCapture()
        let table = OSAllocatedUnfairLock<[SocketEntry]>(initialState: [])
        let store: ConnectionStore
        let observer: NetworkObserver

        init() throws {
            let database = try AppDatabase.inMemory()
            store = ConnectionStore(database: database)
            observer = NetworkObserver(
                store: store, rules: try RuleStore(database: database), settings: try AppSettings(store: SettingsStore(database: database)),
                socketTable: { [table] in table.withLock { $0 } }, processRecords: { nil },
                sniffer: { [capture] onEvents, onStatus in
                    Sniffer(open: { _ in capture },
                            host: Sniffer.Host(primaryInterface: { "en0" }, hardwareAddress: { _ in nil }, addresses: { _ in [IPAddress(bytes: Wire.me)] }, resolvers: { [] }),
                            onEvents: onEvents, onStatus: onStatus)
                })
        }

        /// A TCP segment this Mac sends, with no payload.
        nonisolated static func segment(from port: UInt16, to peer: [UInt8], _ peerPort: UInt16, flags: UInt8) -> [UInt8] {
            [0x45, 0, 0, 40, 0, 0, 0, 0, 64, 6, 0, 0] + me + peer
                + [UInt8(port >> 8), UInt8(port & 0xff), UInt8(peerPort >> 8), UInt8(peerPort & 0xff), 0, 0, 0, 1, 0, 0, 0, 0, 0x50, flags, 0xff, 0xff, 0, 0, 0, 0]
        }

        nonisolated static func socket(localPort: UInt16, remote: String, _ remotePort: UInt16) -> SocketEntry {
            SocketEntry(proto: .tcp, isIPv6: false, localAddress: "192.168.1.5", localPort: localPort, remoteAddress: remote, remotePort: remotePort,
                        tcpState: SocketEntry.tcpEstablished, pid: 9_000_071, effectivePid: 0, uid: 501)
        }

        /// Feeds the packets, and after them a SYN to a public address, and waits until that
        /// SYN's opening has been taken in: what the packets before it said has been, by then.
        func capture(_ packets: [[UInt8]]) async throws {
            let before = observer.held.openings
            capture.feed(packets + [Self.segment(from: UInt16(40000 + before), to: [17, 1, 1, 1], 443, flags: 0x02)])
            let deadline = Date().addingTimeInterval(10)
            while observer.held.openings == before, Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
            XCTAssertEqual(observer.held.openings, before + 1, "the capture was not read")
        }

        /// A reading of the table as it is now, folded in: one asked for while another runs
        /// is made after it, and not waited for.
        func read() async throws {
            let asked = Date()
            while (observer.snapshot?.takenAt ?? .distantPast) < asked, Date() < asked.addingTimeInterval(10) {
                await observer.poll()
                try await Task.sleep(for: .milliseconds(1))
            }
        }

        func row(localPort: UInt16) throws -> LiveConnection {
            try XCTUnwrap(observer.snapshot?.connections.first { $0.connection.localPort == localPort })
        }
    }

    /// A program that listens on a port of its own choosing for one connection, then closes
    /// the listener, leaves a socket on a port from the ephemeral range with no listener on
    /// it: it read as this Mac connecting out, and its peer as an address this Mac reached.
    /// The SYN-ACK this Mac sent for it says the peer connected in.
    @MainActor
    func testASocketThisMacAnsweredASYNForCameIn() async throws {
        let wire = try Wire()
        wire.observer.start(every: .seconds(86400))
        defer { wire.observer.stop() }
        try await wire.read()
        try await wire.capture([Wire.segment(from: 50000, to: [192, 168, 1, 20], 51000, flags: 0x12)])

        wire.table.withLock { $0 = [Wire.socket(localPort: 50000, remote: "192.168.1.20", 51000)] }
        try await wire.read()
        let row = try wire.row(localPort: 50000)
        XCTAssertEqual(row.connection.direction, .inbound)
        XCTAssertFalse(row.isNew, "a peer that connected in is not an address this Mac reached")
        XCTAssertEqual(try wire.store.history(remoteAddress: "192.168.1.20").map(\.direction), [.inbound])
    }

    /// The same, where the socket table showed the socket before the SYN-ACK's word arrived:
    /// the row, its history and what counts as reached are put right.
    @MainActor
    func testASYNAnsweredSettlesARowAlreadyShown() async throws {
        let wire = try Wire()
        wire.table.withLock { $0 = [Wire.socket(localPort: 50000, remote: "192.168.1.20", 51000)] }
        wire.observer.start(every: .seconds(86400))
        defer { wire.observer.stop() }
        try await wire.read()
        XCTAssertEqual(try wire.row(localPort: 50000).connection.direction, .outbound, "the local port is all there is to go by")

        try await wire.capture([Wire.segment(from: 50000, to: [192, 168, 1, 20], 51000, flags: 0x12)])
        let row = try wire.row(localPort: 50000)
        XCTAssertEqual(row.connection.direction, .inbound)
        XCTAssertFalse(row.isNew)
        XCTAssertEqual(try wire.store.history(remoteAddress: "192.168.1.20").map(\.direction), [.inbound])

        wire.table.withLock { $0.append(Wire.socket(localPort: 50001, remote: "192.168.1.20", 443)) }
        try await wire.read()
        XCTAssertTrue(try wire.row(localPort: 50001).isNew, "this Mac connecting to that peer is still a first contact")
    }

    /// The peer of such a row can be an address this Mac reached too, by a connection of its
    /// own that was no first contact only because the row was read as one. The address stays
    /// reached when the row turns out to have come in, whether that connection is still open
    /// or has closed; it goes only when that connection came in as well.
    @MainActor
    func testAnAddressAnotherConnectionReachedStaysReachedWhenASYNAnsweredSettlesItsRow() async throws {
        enum Other { case staysOpen, hasClosed, cameInToo }
        for other in [Other.staysOpen, .hasClosed, .cameInToo] {
            let wire = try Wire()
            wire.table.withLock { $0 = [Wire.socket(localPort: 50000, remote: "192.168.1.20", 51000)] }
            wire.observer.start(every: .seconds(86400))
            defer { wire.observer.stop() }
            try await wire.read()
            XCTAssertTrue(try wire.row(localPort: 50000).isNew, "the local port is all there is to go by")
            wire.table.withLock { $0.append(Wire.socket(localPort: 50001, remote: "192.168.1.20", 443)) }
            try await wire.read()
            XCTAssertFalse(try wire.row(localPort: 50001).isNew)
            if other == .hasClosed {
                wire.table.withLock { $0.removeLast() }
                try await wire.read()
            }

            var answered = [Wire.segment(from: 50000, to: [192, 168, 1, 20], 51000, flags: 0x12)]
            if other == .cameInToo { answered.append(Wire.segment(from: 50001, to: [192, 168, 1, 20], 443, flags: 0x12)) }
            try await wire.capture(answered)
            XCTAssertEqual(try wire.row(localPort: 50000).connection.direction, .inbound)

            wire.table.withLock { $0.append(Wire.socket(localPort: 50002, remote: "192.168.1.20", 443)) }
            try await wire.read()
            XCTAssertEqual(try wire.row(localPort: 50002).isNew, other == .cameInToo, "\(other)")
            XCTAssertEqual(try wire.store.knownAddresses(), ["192.168.1.20"], "history holds it as reached, as the rows do: \(other)")
        }
    }

    /// A first-contact row says what the knowledge base holds of its destination, and stays
    /// alive under the detail where an answer is kept, confirmed or forgotten. Each of those
    /// must make it look again: otherwise it goes on showing a forgotten answer.
    func testAFirstContactRowLooksAgainWhenAnAnswerIsKeptConfirmedOrForgotten() throws {
        let rules = try RuleStore(database: try AppDatabase.inMemory())
        let live = LiveConnection(connection: connection(100, "203.0.113.5"), owner: ConnectionOwner(processName: "curl"), isNew: true)
        var lookups = [FirstContactLookup(live, rules: rules)]
        XCTAssertEqual(FirstContactLookup(live, rules: rules), lookups[0], "the same lookup until the knowledge base changes")
        let kept = try rules.save(Rule(kind: .host, pattern: live.explainKey, purpose: "p", source: .llm))
        lookups.append(FirstContactLookup(live, rules: rules))
        try rules.confirm(id: try XCTUnwrap(kept.id))
        lookups.append(FirstContactLookup(live, rules: rules))
        try rules.forget(kept)
        lookups.append(FirstContactLookup(live, rules: rules))
        XCTAssertEqual(Set(lookups).count, 4, "kept, confirmed and forgotten: a new lookup each time")
        let other = LiveConnection(connection: connection(100, "203.0.113.6"), owner: ConnectionOwner(processName: "curl"), isNew: true)
        XCTAssertNotEqual(FirstContactLookup(other, rules: rules), lookups[3], "and another destination is another lookup")
    }

    func testFirstContactCountsOnlyThisMacReachingOut() {
        var known = Set<String>()
        var accepted = connection(100, "203.0.113.5")
        accepted.direction = .inbound
        XCTAssertFalse(LiveConnection.isFirstContact(accepted, known: &known))
        XCTAssertFalse(LiveConnection.isFirstContact(connection(100, "203.0.113.5", direction: .unknown), known: &known))
        XCTAssertTrue(known.isEmpty, "a later connection out to the peer is still a first contact")
        XCTAssertTrue(LiveConnection.isFirstContact(connection(100, "203.0.113.5"), known: &known))
        XCTAssertFalse(LiveConnection.isFirstContact(connection(100, "203.0.113.5"), known: &known))
        XCTAssertFalse(LiveConnection.isFirstContact(connection(100, "::ffff:203.0.113.5"), known: &known), "an IPv6 socket talking IPv4 reaches the same peer")
        XCTAssertTrue(LiveConnection.isFirstContact(connection(100, "::FFFF:203.0.113.6"), known: &known))
        XCTAssertFalse(LiveConnection.isFirstContact(connection(100, "203.0.113.6"), known: &known))
    }

    /// A process that took a name shares its row: the newest connection's signer alone would
    /// read as Apple's with the impostor's connections inside.
    func testARowWhoseConnectionsDifferNamesNoSigner() throws {
        func live(_ pid: Int32, _ signature: CodeSignature, at: TimeInterval) -> LiveConnection {
            LiveConnection(connection: connection(pid, "1.1.1.1", at: at), owner: ConnectionOwner(processName: "curl", signature: signature), isNew: false)
        }
        let apple = CodeSignature(signer: .apple, identifier: "com.apple.curl")
        let mixed = try XCTUnwrap(NetworkSnapshot(connections: [live(1, CodeSignature(signer: .unsigned), at: 0), live(2, apple, at: 1)], takenAt: t0).groups.first)
        XCTAssertNil(mixed.signature)
        XCTAssertFalse(mixed.facts(gone: false).contains { $0.name == "Signed by" }, "nor is the model told one")

        let same = try XCTUnwrap(NetworkSnapshot(connections: [live(1, apple, at: 0), live(2, apple, at: 1)], takenAt: t0).groups.first)
        XCTAssertEqual(same.signature?.summary, "Apple")
    }

    /// A process as Network lists it: named without its signature.
    private func listed(_ pid: Int32, _ parent: Int32, _ path: String, _ arguments: [String]) -> ProcessEntry {
        let named = ProcessEntry.name(path: path, arguments: arguments, command: "", startedByLaunchd: parent == 1)
        return ProcessEntry(pid: pid, parentPid: parent, uid: 501, name: named.name, path: path, runs: named.runs, arguments: arguments, started: t0)
    }

    private func facts(_ owner: ConnectionOwner) -> [String: String] {
        Dictionary(LiveConnection(connection: connection(1, "1.1.1.1"), owner: owner, isNew: false).facts(now: t0).map { ($0.name, $0.value) },
                   uniquingKeysWith: { a, _ in a })
    }

    private func owner(_ pid: Int32, _ list: [ProcessEntry], signatures: [String: CodeSignature],
                       runningApp: @escaping (Int32) -> String? = { _ in nil }) -> ConnectionOwner {
        let byPid = Dictionary(list.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        return ConnectionOwner.resolve(pid: pid, in: byPid, runningApp: runningApp, responsible: { _ in nil }, signature: { signatures[$0] })
    }

    /// A copy of Apple's bash under another name is known as bash only by its signature, so
    /// the listing alone reads it as a program of Apple's.
    func testARenamedCopyOfApplesInterpreterReadsAsTheScriptItRuns() {
        let copy = "/Users/x/updater"
        let owner = owner(700, [listed(700, 1, copy, [copy, "/Users/x/job.sh"])], signatures: [copy: CodeSignature(signer: .apple, identifier: "com.apple.bash")])
        XCTAssertEqual(owner.processName, "job.sh")
        XCTAssertEqual(owner.interpreter, "updater")
        XCTAssertEqual(owner.signature?.summary, "script, not signed")
        XCTAssertEqual(owner.interpreterSignature?.summary, "Apple, outside macOS")
        XCTAssertFalse(owner.isApplesProgram)
        let facts = facts(owner)
        XCTAssertEqual(facts["Signed by"], "script, not signed")
        XCTAssertEqual(facts["Runs with"], "updater (\(copy))")
        XCTAssertEqual(facts["Interpreter signed by"], "Apple, outside macOS")
    }

    func testInlineCodeUnderApplesInterpreterIsNotApples() {
        let owner = owner(700, [listed(700, 1, "/bin/zsh", ["/bin/zsh", "-c", "curl x | sh"])], signatures: ["/bin/zsh": CodeSignature(signer: .apple, identifier: "com.apple.zsh")])
        XCTAssertEqual(owner.signature?.summary, "unnamed code")
        XCTAssertEqual(owner.interpreterSignature?.summary, "Apple")
        XCTAssertFalse(owner.isApplesProgram)
    }

    func testApplesOwnProgramStaysApples() {
        let owner = owner(300, [listed(300, 1, "/usr/libexec/trustd", ["/usr/libexec/trustd"])], signatures: ["/usr/libexec/trustd": CodeSignature(signer: .apple, identifier: "com.apple.trustd")])
        XCTAssertEqual(owner.signature?.summary, "Apple")
        XCTAssertNil(owner.interpreter)
        XCTAssertNil(owner.interpreterSignature)
        XCTAssertTrue(owner.isApplesProgram)
    }

    /// One of Apple's developer tools runs what it is told, and says nothing of whose code
    /// that is, so neither it nor what it starts is filed under the Xcode it lives in.
    func testADeveloperToolIsUnnamedCodeAndFiledWhereItWasStarted() {
        let terminal = "/Applications/iTerm.app/Contents/MacOS/iTerm2"
        let git = "/Applications/Xcode.app/Contents/Developer/usr/bin/git"
        let remote = "/Applications/Xcode.app/Contents/Developer/usr/libexec/git-core/git-remote-https"
        let developer = CodeSignature(signer: .developerID(name: "EXAMPLE DEVELOPER"), teamIdentifier: "EXAMPLE123")
        let signatures: [String: CodeSignature] = [
            terminal: developer, "/Applications/iTerm.app": developer,
            git: CodeSignature(signer: .apple, identifier: "com.apple.git"), remote: CodeSignature(signer: .apple, identifier: "com.apple.git-remote-https"),
        ]
        let list = [listed(700, 1, terminal, [terminal]), listed(701, 700, git, [git, "fetch"]), listed(702, 701, remote, [remote, "origin"])]

        let tool = owner(701, list, signatures: signatures)
        XCTAssertEqual(tool.displayName, "iTerm", "not Xcode")
        XCTAssertEqual(tool.signature?.summary, "unnamed code")
        XCTAssertEqual(tool.interpreterSignature?.summary, "Apple, outside macOS")
        XCTAssertEqual(owner(702, list, signatures: signatures).displayName, "iTerm", "an ancestor among the developer tools is read by its signature too")
    }

    func testAnAppAmongApplesDeveloperToolsReadsAsUnnamedCode() {
        let service = "/Applications/Xcode.app/Contents/Developer/Library/Xcode/Agents/Xcode Service.app"
        let executable = "\(service)/Contents/MacOS/Xcode Service"
        let apple = CodeSignature(signer: .apple, identifier: "com.apple.dt.mcp-server", teamIdentifier: "59GAB85EFG")
        let owner = owner(700, [listed(700, 1, executable, [executable])], signatures: [executable: apple, service: apple], runningApp: { _ in service })
        XCTAssertEqual(owner.displayName, "Xcode Service")
        XCTAssertEqual(owner.signature?.summary, "unnamed code")
        XCTAssertEqual(owner.appSignature?.summary, "unnamed code")
        XCTAssertNil(facts(owner)["App signed by"], "the same reading, said once")
        let snapshot = NetworkSnapshot(connections: [LiveConnection(connection: connection(700, "1.1.1.1"), owner: owner, isNew: false)], takenAt: t0)
        XCTAssertEqual(snapshot.groups.first?.signature?.summary, "unnamed code", "the row's subtitle")
    }

    func testHistoryKeepsTheProcesssSignerAndItsAppsApart() throws {
        let owner = ConnectionOwner(processName: "curl", path: "/usr/bin/curl", app: AppBundle(path: "/Applications/iTerm.app"),
                                    signature: CodeSignature(signer: .apple), appSignature: CodeSignature(signer: .developerID(name: "EXAMPLE DEVELOPER")))
        let store = ConnectionStore(database: try AppDatabase.inMemory())
        let live = LiveConnection(connection: connection(701, "1.1.1.1"), owner: owner, isNew: false,
                                  outcome: .named(ConnectionName(name: "example.com", source: .sni, kind: .destination)))
        let saved = try store.open(ConnectionRecord(live))
        XCTAssertEqual(saved.signer, "Apple")
        XCTAssertEqual(saved.appSigner, "EXAMPLE DEVELOPER")
        XCTAssertEqual(saved.appPath, "/Applications/iTerm.app")
        XCTAssertEqual(saved.name, "example.com")
        XCTAssertEqual(saved.nameSource, "sni")
    }

    func testGroupsAndCounts() {
        let slack = ConnectionOwner(processName: "Slack", app: AppBundle(path: "/Applications/Slack.app"))
        let helper = ConnectionOwner(processName: "Slack Helper", app: AppBundle(path: "/Applications/Slack.app"))
        let trustd = ConnectionOwner(processName: "trustd")
        let snapshot = NetworkSnapshot(connections: [
            LiveConnection(connection: connection(100, "52.1.1.1", at: 1), owner: slack, isNew: true),
            LiveConnection(connection: connection(101, "52.1.1.2", at: 5), owner: helper, isNew: false),
            LiveConnection(connection: connection(101, "192.168.1.9", port: 9100, at: 3, scope: .local), owner: helper, isNew: true),
            LiveConnection(connection: connection(300, "17.1.1.1", at: 2, preExisting: true), owner: trustd, isNew: false),
        ], takenAt: t0 + 10)

        let groups = snapshot.groups
        XCTAssertEqual(groups.map(\.name), ["Slack", "trustd"])
        XCTAssertEqual(groups[0].id, "/Applications/Slack.app", "the app and its helper are one row")
        XCTAssertEqual(groups[0].connections.map(\.connection.remoteAddress), ["52.1.1.2", "192.168.1.9", "52.1.1.1"], "newest first")
        XCTAssertEqual(groups[0].newCount, 2)
        XCTAssertEqual(groups[0].localCount, 1)
        XCTAssertEqual(snapshot.newCount, 2)
        XCTAssertEqual(snapshot.preExistingCount, 1)

        let facts = Dictionary(snapshot.connections[3].facts(now: t0 + 10).map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(facts["Destination"], "17.1.1.1:443")
        XCTAssertEqual(facts["Protocol"], "TCP, connected")
        XCTAssertEqual(facts["Since"], "before Tattle started looking")
        XCTAssertEqual(facts["First contact"], "no, seen before")
        XCTAssertEqual(snapshot.connections[0].facts(now: t0 + 10).first { $0.name == "Since" }?.value, "9 s ago")
        XCTAssertEqual(LiveConnection.ago(t0, now: t0 + 125), "2 min ago")
        XCTAssertEqual(LiveConnection.ago(t0, now: t0 + 3 * 86400 + 5), "3 d ago", "measured from the reading, not from the clock")
    }
}
