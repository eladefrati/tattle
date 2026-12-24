import XCTest
@testable import tattle

final class StartupSnapshotTests: XCTestCase {
    private func job(_ label: String, scope: LaunchdItem.Scope = .userAgent, program: String? = "/usr/bin/x", plist: String? = nil, triggers: [Trigger] = [.atLoad], disabled: Bool = false, placeholder: Bool = false) -> LaunchdItem {
        LaunchdItem(label: label, scope: scope, plistURL: URL(fileURLWithPath: plist ?? "/Library/LaunchAgents/\(label).plist"),
                    program: program, arguments: ["--run"], triggers: triggers, disabled: disabled,
                    associatedBundleIdentifiers: [], isPlaceholder: placeholder)
    }

    private func login(_ identifier: String, name: String, kind: LoginItem.Kind, url: String? = nil, executable: String? = nil,
                       container: String? = nil, developer: String? = nil, team: String? = nil, bundle: String? = nil,
                       enabled: Bool = true, allowed: Bool = true, legacy: Bool = false) -> LoginItem {
        LoginItem(identifier: identifier, name: name, kind: kind, developerName: developer, teamIdentifier: team,
                  bundleIdentifier: bundle, executablePath: executable, url: url, container: container,
                  enabled: enabled, allowed: allowed, hidden: false, notified: false, legacy: legacy)
    }

    /// What keeps an item from running comes before when it runs, so the sentence never says it
    /// starts under a State that says it does not.
    func testWhyHereSaysWhenItRunsOrWhatStopsIt() {
        func item(_ trigger: String?, _ state: StartupItem.State = .notLoaded, parent: String? = nil) -> StartupItem {
            StartupItem(id: "a", label: "a", group: .userAgents, name: "a", program: "/x", trigger: trigger, state: state, parent: parent, isLoginItem: false)
        }
        XCTAssertEqual(item("at login, kept running").whyHere(gone: false), "It runs at login, kept running.")
        XCTAssertEqual(item("at login, by its app", .enabled, parent: "Acme").whyHere(gone: false), "It runs at login, by its app. It belongs to Acme.")
        XCTAssertEqual(item("at login", .disabled).whyHere(gone: false), "It is disabled, so macOS does not start it.")
        XCTAssertEqual(item("at login", .off).whyHere(gone: false), "It is switched off in System Settings, so it does not run.")
        XCTAssertEqual(item("at login", .notTurnedOn).whyHere(gone: false), "Its app has not turned it on, so it does not run.")
        XCTAssertEqual(item("at login", .notTurnedOn).whyHere(gone: true), "Its app had not turned it on, so it did not run.")
        XCTAssertEqual(item("never", .placeholder).whyHere(gone: false), "Its file is empty, so nothing runs.")
        XCTAssertEqual(item(nil, .unreadable(reason: "x")).whyHere(gone: false), "Tattle could not read its file, so when it runs is not known.")
        XCTAssertEqual(item(nil, .enabled).whyHere(gone: false), "Nothing says when it runs.")
        XCTAssertEqual(item("at login", .running(pid: 1), parent: "Acme").whyHere(gone: true), "It ran at login. It belonged to Acme.")
    }

    /// A schedule that is only listed is not said to be when the item runs, whatever stands
    /// beside it.
    func testWhyHereClaimsNoStartForAListedSchedule() throws {
        let january = Calendar.current.monthSymbols[0], july = Calendar.current.monthSymbols[6]
        let listed = Trigger.CalendarEntry(minute: 0, hour: 3, month: 1), other = Trigger.CalendarEntry(minute: 0, hour: 4, weekday: 1, month: 7)
        let daily = Trigger.CalendarEntry(minute: 30, hour: 10)
        let cases: [(triggers: [Trigger], when: String, now: String, gone: String)] = [
            ([.calendar([listed])], "set for \(january), 03:00",
             "It is set for \(january), 03:00.", "It was set for \(january), 03:00."),
            ([.calendar([listed, other])], "set for \(january), 03:00; set for \(july), Mondays, 04:00",
             "It is set for \(january), 03:00; \(july), Mondays, 04:00.", "It was set for \(january), 03:00; \(july), Mondays, 04:00."),
            ([.atLoad, .keepAlive, .calendar([listed])], "at login, kept running, set for \(january), 03:00",
             "It runs at login, kept running, and is set for \(january), 03:00.", "It ran at login, kept running, and was set for \(january), 03:00."),
            ([.calendar([daily, listed]), .watchPaths(["/a"])], "daily at 10:30; set for \(january), 03:00, when /a changes",
             "It runs daily at 10:30, when /a changes, and is set for \(january), 03:00.",
             "It ran daily at 10:30, when /a changes, and was set for \(january), 03:00."),
            ([.atLoad, .calendar([daily])], "at login, daily at 10:30", "It runs at login, daily at 10:30.", "It ran at login, daily at 10:30."),
        ]
        for (triggers, when, now, gone) in cases {
            let row = try XCTUnwrap(StartupSnapshot.build(
                launchd: .init(items: [job("com.acme.agent", triggers: triggers)], appleCount: 0, unreadable: []), loginItems: [],
                state: LaunchctlState(), signature: { _ in nil }).items.first)
            XCTAssertEqual(row.trigger, when)
            XCTAssertEqual(row.triggerParts.map(\.text).joined(), when)
            XCTAssertEqual(row.whyHere(gone: false), now)
            XCTAssertEqual(row.whyHere(gone: true), gone)
        }
    }

    func testJoinsRegisteredPlistAndGroupsTheRest() {
        let launchd = LaunchdReader.Result(items: [
            job("com.acme.updater"),
            job("com.other.daemon", scope: .daemon, triggers: [.keepAlive]),
            job("com.empty", placeholder: true),
            job("com.off", disabled: true),
        ], appleCount: 880, unreadable: [])
        let loginItems = [
            login("8.com.acme.updater", name: "Acme Updater", kind: .agent, url: "file:///Library/LaunchAgents/com.acme.updater.plist",
                  executable: "/usr/bin/x", container: "Acme Inc", developer: "Acme Inc", team: "TEAM1", legacy: true),
            login("Acme Inc", name: "Acme Inc", kind: .other(type: 0x20)),
            login("2.com.example.magnet", name: "Magnet", kind: .app, url: "file:///Applications/Magnet.app/", bundle: "com.example.magnet"),
            login("4.com.example.magnetLauncher", name: "magnetLauncher", kind: .loginItemHelper, url: "Contents/Library/LoginItems/magnetLauncher.app",
                  container: "2.com.example.magnet", bundle: "com.example.magnetLauncher", enabled: false, allowed: true),
            login("64.com.example.importer", name: "importer", kind: .spotlightImporter, url: "Contents/Library/Spotlight/Foo.mdimporter", container: "2.com.example.magnet", allowed: false),
            login("2.com.example.logic", name: "Logic", kind: .app, url: "file:///Applications/Logic.app/", bundle: "com.example.logic", enabled: false, allowed: true),
            login("4096.com.example.podcasts", name: "Podcasts refresh", kind: .backgroundRefresh, container: "2.com.example.logic", enabled: true, allowed: false),
        ]
        var state = LaunchctlState()
        state.gui.services = ["com.acme.updater": .init(pid: 42, lastExitStatus: nil), "application.com.example.magnet.123.456": .init(pid: 7, lastExitStatus: nil)]
        state.system.services = ["com.other.daemon": .init(pid: nil, lastExitStatus: 1)]
        let snapshot = StartupSnapshot.build(launchd: launchd, loginItems: loginItems, state: state, signature: { path in
            path == "/usr/bin/x" ? CodeSignature(signer: .developerID(name: "Acme"), teamIdentifier: "TEAM1") : nil
        })

        XCTAssertEqual(snapshot.appleCount, 880)
        XCTAssertEqual(snapshot.items.count, 8, "developer groups and container-only apps are not rows")
        let extensions = snapshot.items(in: .extensions)
        XCTAssertEqual(extensions.map(\.name), ["importer"])
        XCTAssertEqual(extensions[0].trigger, "when Spotlight indexes its files")
        XCTAssertEqual(extensions[0].state, .off)
        XCTAssertEqual(extensions[0].parent, "Magnet")

        let updater = snapshot.items(in: .userAgents).first { $0.label == "com.acme.updater" }!
        XCTAssertEqual(updater.name, "Acme Updater", "the login-items name wins over the label")
        XCTAssertEqual(updater.state, .running(pid: 42))
        XCTAssertEqual(updater.developer, "Acme Inc")
        XCTAssertTrue(updater.isLoginItem)
        XCTAssertEqual(updater.runs, "/usr/bin/x --run")
        XCTAssertEqual(updater.trigger, "at login")
        XCTAssertEqual(updater.facts.map(\.name), ["Runs", "When", "State", "Signed by", "Team", "Developer", "Plist"])
        let prompt = Prompt.build(instructions: "", request: ExplainRequest(kind: .launchItem, key: updater.explainKey, facts: updater.facts), redactor: .addressesOnly)
        XCTAssertTrue(prompt.contains(#"{"name":"Runs","value":"/usr/bin/x (1 argument, not sent)"}"#),
                      "arguments can carry tokens and addresses: only the program goes out")
        XCTAssertEqual(snapshot.items.filter { $0.label == "com.acme.updater" }.count, 1, "joined, not duplicated")

        XCTAssertEqual(snapshot.items(in: .daemons).first?.state, .idle(lastExitStatus: 1))
        XCTAssertEqual(snapshot.items(in: .daemons).first?.trigger, "kept running")
        XCTAssertEqual(snapshot.items(in: .userAgents).first { $0.label == "com.empty" }?.state, .placeholder)
        XCTAssertEqual(snapshot.items(in: .userAgents).first { $0.label == "com.off" }?.state, .disabled)

        let apps = snapshot.items(in: .loginItems)
        XCTAssertEqual(apps.map(\.name), ["Magnet"], "only apps, as in System Settings' Open at Login")
        XCTAssertEqual(apps[0].label, "com.example.magnet")
        XCTAssertEqual(apps[0].state, .running(pid: 7))
        XCTAssertEqual(apps[0].runs, "/Applications/Magnet.app")
        let background = snapshot.items(in: .background)
        XCTAssertEqual(background.map(\.name), ["magnetLauncher", "Podcasts refresh"])
        XCTAssertEqual(background[0].state, .notTurnedOn, "allowed, but its app has not turned it on")
        XCTAssertEqual(background[0].parent, "Magnet")
        XCTAssertEqual(background[0].runs, "/Applications/Magnet.app/Contents/Library/LoginItems/magnetLauncher.app")
        XCTAssertEqual(background[1].state, .off, "set by the app but switched off by the user")
    }

    /// A helper or an agent an app registers runs only when its app has turned it on (the
    /// enabled bit) and System Settings allows it (the allowed bit). The allowed bit stays set
    /// on a record its app has not turned on, and launchd then has no job for it.
    func testARegisteredHelperOrAgentIsOnOnlyWhenItsAppTurnedItOnAndSettingsAllowIt() {
        let settingsOff = "It is switched off in System Settings, so it does not run."
        let appOff = "Its app has not turned it on, so it does not run."
        let cases: [(enabled: Bool, allowed: Bool, stopped: String?)] = [
            (true, true, nil), (true, false, settingsOff), (false, true, appOff), (false, false, appOff),
        ]
        for (enabled, allowed, stopped) in cases {
            let app = login("2.com.example.app", name: "Example", kind: .app, url: "file:///Applications/Example.app/",
                            bundle: "com.example.app", enabled: false, allowed: true)
            // As macOS records an agent registered from inside its app: no bundle id, paths
            // relative to the app.
            let agent = login("8.com.example.launcher", name: "ExampleLauncher", kind: .agent,
                              url: "Contents/Library/LaunchAgents/com.example.launcher.plist", executable: "Contents/Resources/ExampleLauncher",
                              container: "2.com.example.app", enabled: enabled, allowed: allowed)
            let helper = login("4.com.example.helper", name: "ExampleHelper", kind: .loginItemHelper,
                               url: "Contents/Library/LoginItems/ExampleHelper.app", container: "2.com.example.app",
                               bundle: "com.example.helper", enabled: enabled, allowed: allowed)
            let rows = StartupSnapshot.build(launchd: .init(items: [], appleCount: 0, unreadable: []), loginItems: [app, agent, helper],
                                             state: LaunchctlState(), signature: { _ in nil }).items(in: .background)
            XCTAssertEqual(rows.map(\.name), ["ExampleHelper", "ExampleLauncher"])
            for row in rows {
                let bits = "\(row.name), enabled \(enabled), allowed \(allowed)"
                XCTAssertEqual(row.state.text, stopped == nil ? "on" : "off", bits)
                XCTAssertEqual(row.state.isActive, stopped == nil, bits)
                XCTAssertEqual(row.whyHere(gone: false), (stopped ?? "It runs \(row.trigger ?? "").") + " It belongs to Example.", bits)
            }
        }
    }

    /// An app in a temporary folder with a launchd plist inside it, and macOS's records of the
    /// app and of the job the app registered from that plist: no bundle identifier, and paths
    /// relative to the app.
    private func registered(_ kind: LoginItem.Kind = .agent, executable: String = "Contents/Resources/ExampleLauncher",
                            plist: [String: Any]?) throws -> (records: [LoginItem], app: URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let app = folder.appending(path: "Example.app")
        let relative = "Contents/Library/\(kind == .daemon ? "LaunchDaemons" : "LaunchAgents")/com.example.launcher.plist"
        if let plist {
            let url = app.appending(path: relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
        }
        return ([
            login("2.com.example.app", name: "Example", kind: .app, url: "file://\(app.path)/", bundle: "com.example.app", enabled: false, allowed: true),
            login("\(kind == .daemon ? 16 : 8).com.example.launcher", name: "ExampleLauncher", kind: kind, url: relative, executable: executable,
                  container: "2.com.example.app"),
        ], app)
    }

    private func row(_ records: [LoginItem], state: LaunchctlState = LaunchctlState(),
                     signature: (String) -> CodeSignature? = { _ in nil }) throws -> StartupItem {
        let snapshot = StartupSnapshot.build(launchd: .init(items: [], appleCount: 0, unreadable: []), loginItems: records, state: state, signature: signature)
        return try XCTUnwrap(snapshot.items(in: .background).first)
    }

    /// The plist inside the app says where launchd loads a registered agent and under which
    /// label: one limited to `Background` is in `user/<uid>`.
    func testARegisteredAgentIsRunningWhereItsPlistInTheAppLoadsIt() throws {
        func state(gui: [String: Int32] = [:], user: [String: Int32] = [:], system: [String: Int32] = [:]) -> LaunchctlState {
            var state = LaunchctlState()
            state.gui.services = gui.mapValues { .init(pid: $0, lastExitStatus: nil) }
            state.user.services = user.mapValues { .init(pid: $0, lastExitStatus: nil) }
            state.system.services = system.mapValues { .init(pid: $0, lastExitStatus: nil) }
            return state
        }
        let program = "Contents/Resources/ExampleLauncher"
        let background = try registered(plist: ["Label": "com.example.launcher", "BundleProgram": program, "LimitLoadToSessionType": "Background", "KeepAlive": true]).records
        XCTAssertEqual(try row(background, state: state(user: ["com.example.launcher": 8])).state, .running(pid: 8))
        XCTAssertEqual(try row(background, state: state(gui: ["com.example.launcher": 8])).state, .enabled, "not the domain its plist names")
        XCTAssertEqual(try row(background).state, .enabled)
        XCTAssertEqual(try row(background, state: state(user: ["com.example.launcher": 8])).explainKey, "8.com.example.launcher", "answers stay under the key they were kept under")

        let aqua = try registered(plist: ["Label": "com.example.launcher", "BundleProgram": program]).records
        XCTAssertEqual(try row(aqua, state: state(gui: ["com.example.launcher": 7])).state, .running(pid: 7))
        XCTAssertEqual(try row(aqua, state: state(user: ["com.example.launcher": 7])).state, .enabled, "not the domain its plist names")

        // The label is the plist's, whatever the record's identifier and the file are called.
        let renamed = try registered(plist: ["Label": "com.example.agent", "BundleProgram": program]).records
        XCTAssertEqual(try row(renamed, state: state(gui: ["com.example.agent": 6])).state, .running(pid: 6))
        XCTAssertEqual(try row(renamed, state: state(gui: ["com.example.launcher": 6])).state, .enabled)

        let daemon = try registered(.daemon, plist: ["Label": "com.example.launcher", "BundleProgram": program]).records
        XCTAssertEqual(try row(daemon, state: state(system: ["com.example.launcher": 5])).state, .running(pid: 5))
        XCTAssertEqual(try row(daemon, state: state(gui: ["com.example.launcher": 5], user: ["com.example.launcher": 5])).state, .enabled)

        // Switched off, it is still shown running while launchd has it.
        var off = background
        off[1].allowed = false
        XCTAssertEqual(try row(off, state: state(user: ["com.example.launcher": 8])).state, .running(pid: 8))
        XCTAssertEqual(try row(off).state, .off)
    }

    /// launchd can have a registered agent's job and not be running it: on demand, or after it
    /// exited. It reads as any loaded job does. One launchd does not have, or that is switched
    /// off, reads by its switches.
    func testARegisteredAgentThatIsLoadedAndNotRunningReadsAsNotRunning() throws {
        func state(_ status: Int32?, in domain: WritableKeyPath<LaunchctlState, LaunchctlState.Domain> = \.gui) -> LaunchctlState {
            var state = LaunchctlState()
            state[keyPath: domain].services = ["com.example.launcher": .init(pid: nil, lastExitStatus: status)]
            return state
        }
        let agent = try registered(plist: ["Label": "com.example.launcher", "BundleProgram": "Contents/Resources/ExampleLauncher"]).records
        XCTAssertEqual(try row(agent, state: state(nil)).state, .idle(lastExitStatus: nil))
        XCTAssertEqual(try row(agent, state: state(1)).state, .idle(lastExitStatus: 1))
        XCTAssertEqual(try row(agent, state: state(nil, in: \.user)).state, .enabled, "not the domain its plist names")
        XCTAssertEqual(try row(agent).state, .enabled)

        let unread = try registered(plist: nil).records
        XCTAssertEqual(try row(unread, state: state(nil, in: \.user)).state, .idle(lastExitStatus: nil))
        var running = state(0)
        running.user.services = ["com.example.launcher": .init(pid: 8, lastExitStatus: nil)]
        XCTAssertEqual(try row(unread, state: running).state, .running(pid: 8), "the domain where it runs")

        for (enabled, allowed, expected) in [(true, false, StartupItem.State.off), (false, true, .notTurnedOn)] {
            var records = agent
            (records[1].enabled, records[1].allowed) = (enabled, allowed)
            XCTAssertEqual(try row(records, state: state(nil)).state, expected)
        }
    }

    /// With no plist to say which, a registered agent is looked for in both of the user's
    /// domains: by its bundle identifier, else by the label in the record's identifier.
    func testARegisteredAgentWhosePlistIsNotReadIsLookedForInBothOfTheUsersDomains() throws {
        func state(_ domain: WritableKeyPath<LaunchctlState, LaunchctlState.Domain>, _ label: String) -> LaunchctlState {
            var state = LaunchctlState()
            state[keyPath: domain].services = [label: .init(pid: 8, lastExitStatus: nil)]
            return state
        }
        let named = [login("8.com.example.agent", name: "Agent", kind: .agent, bundle: "com.example.job")]
        XCTAssertEqual(try row(named, state: state(\.user, "com.example.job")).state, .running(pid: 8))
        XCTAssertEqual(try row(named, state: state(\.gui, "com.example.job")).state, .running(pid: 8))
        XCTAssertEqual(try row(named, state: state(\.system, "com.example.job")).state, .enabled, "a daemon's job is not the agent's")

        let unread = try registered(plist: nil).records
        XCTAssertEqual(try row(unread, state: state(\.user, "com.example.launcher")).state, .running(pid: 8))
        XCTAssertEqual(try row(unread, state: state(\.gui, "com.example.launcher")).state, .running(pid: 8))

        let daemon = [login("16.com.example.daemon", name: "Daemon", kind: .daemon, bundle: "com.example.job")]
        XCTAssertEqual(try row(daemon, state: state(\.system, "com.example.job")).state, .running(pid: 8))
        XCTAssertEqual(try row(daemon, state: state(\.user, "com.example.job")).state, .enabled)

        // A helper is an app, which launchd has in the GUI session alone.
        let helper = [login("4.com.example.helper", name: "Helper", kind: .loginItemHelper, bundle: "com.example.helper")]
        XCTAssertEqual(try row(helper, state: state(\.gui, "com.example.helper")).state, .running(pid: 8))
        XCTAssertEqual(try row(helper, state: state(\.user, "com.example.helper")).state, .enabled)
    }

    /// What a registered agent runs is what its plist inside the app says, read as any launch
    /// item's line is: the program the app's bundle holds, or the plist's own, with its
    /// arguments.
    func testARegisteredAgentIsReadByTheLineOfItsPlistInTheApp() throws {
        let publisher = CodeSignature(signer: .developerID(name: "Example"), teamIdentifier: "TEAM1")
        let reading: (String) -> CodeSignature? = { $0 == "/bin/sh" ? CodeSignature(signer: .apple, identifier: "com.apple.sh") : publisher }

        let script = try row(try registered(plist: ["Label": "com.example.launcher", "ProgramArguments": ["/bin/sh", "/x/job.sh"]]).records, signature: reading)
        XCTAssertEqual(script.runs, "/bin/sh /x/job.sh")
        XCTAssertEqual(script.signature?.summary, "script, not signed")
        XCTAssertEqual(script.identity, CodeIdentity.command("/bin/sh /x/job.sh", file: "/x/job.sh"))
        XCTAssertNil(script.plistURL, "the page offers nothing for a plist inside an app")

        let (records, app) = try registered(plist: ["Label": "com.example.launcher", "BundleProgram": "Contents/MacOS/Example",
                                                    "ProgramArguments": ["Example", "--background"]])
        let bundled = try row(records, signature: reading)
        XCTAssertEqual(bundled.program, app.appending(path: "Contents/MacOS/Example").path, "the plist's, not the record's")
        XCTAssertEqual(bundled.arguments, ["--background"])
        XCTAssertEqual(bundled.signature, publisher)

        // The usual plist names the bundle's program and no arguments: the row is the one the
        // record alone gives, and so is what an answer for it is kept under.
        let usual = try registered(plist: ["Label": "com.example.launcher", "BundleProgram": "Contents/Resources/ExampleLauncher", "KeepAlive": true])
        let unread = try registered(plist: nil)
        for reading in [reading, { _ in CodeSignature(signer: .adHoc, codeHash: "abc") }, { _ in CodeSignature(signer: .unsigned) }] {
            let (read, record) = (try row(usual.records, signature: reading), try row(unread.records, signature: reading))
            XCTAssertEqual(read.program?.replacingOccurrences(of: usual.app.path, with: ""), record.program?.replacingOccurrences(of: unread.app.path, with: ""))
            XCTAssertEqual(read.arguments, [])
            XCTAssertEqual(read.signature, record.signature)
            XCTAssertEqual(read.codeVersion, .file(usual.app.appending(path: "Contents/Resources/ExampleLauncher").path))
            XCTAssertEqual(record.codeVersion, .file(unread.app.appending(path: "Contents/Resources/ExampleLauncher").path))
        }
    }

    /// Nor does its developer stand for the file that runs, whether macOS's record of the item
    /// names it or the record of its app.
    func testARegisteredItemThatChangesItsRootShowsNoDeveloper() throws {
        for kind in [LoginItem.Kind.agent, .daemon] {
            for named in [0, 1] {
                func facts(_ plist: [String: Any]) throws -> [String] {
                    var records = try registered(kind, plist: plist.merging(["Label": "com.example.launcher", "Program": "/x/tool"]) { a, _ in a }).records
                    records[named].developerName = "EXAMPLE DEVELOPER"
                    records[1].teamIdentifier = "EXAMPLE123"
                    return try row(records).facts.map(\.name).filter { ["Developer", "Team"].contains($0) }
                }
                XCTAssertEqual(try facts([:]), ["Team", "Developer"], "\(kind)")
                XCTAssertEqual(try facts(["RootDirectory": "/.."]), ["Team", "Developer"], "\(kind)")
                XCTAssertEqual(try facts(["RootDirectory": "/x"]), [], "\(kind)")
            }
        }
    }

    /// Under another root folder the path names another file, for a registered agent or
    /// daemon as for any launch item.
    func testARegisteredItemThatChangesItsRootDoesNotNameTheProgram() throws {
        let apple: (String) -> CodeSignature? = { _ in CodeSignature(signer: .apple, identifier: "com.apple.ls") }
        for kind in [LoginItem.Kind.agent, .daemon] {
            let rooted = try row(try registered(kind, executable: "/bin/ls", plist: ["Label": "com.example.launcher", "Program": "/bin/ls", "RootDirectory": "/x"]).records,
                                 signature: apple)
            XCTAssertEqual(rooted.signature?.signer, .launchItem(applesProgram: nil), "\(kind)")
            XCTAssertFalse(rooted.facts.contains { $0.name == "Runs Apple's" }, "the path does not say which file runs: \(kind)")

            let plain = try row(try registered(kind, executable: "/bin/ls", plist: ["Label": "com.example.launcher", "Program": "/bin/ls"]).records, signature: apple)
            XCTAssertEqual(plain.facts.first { $0.name == "Runs Apple's" }?.value, "ls", "\(kind)")
        }
    }

    /// launchd labels an app's job `application.<bundle id>.<number>.<number>`, with a UUID
    /// after the numbers for some. Another app's bundle id can start with this one's, and an
    /// agent can carry this one's as its label.
    func testAnAppThatOpensAtLoginIsRunningByTheJobLaunchdNamesForIt() {
        let app = login("2.com.example.app", name: "Example", kind: .app, url: "file:///Applications/Example.app/", bundle: "com.example.app")
        func state(_ services: [String: Int32?]) -> StartupItem.State? {
            var state = LaunchctlState()
            state.gui.services = services.mapValues { .init(pid: $0, lastExitStatus: nil) }
            return StartupSnapshot.build(launchd: .init(items: [], appleCount: 0, unreadable: []), loginItems: [app], state: state,
                                         signature: { _ in nil }).items.first?.state
        }
        XCTAssertEqual(state(["application.com.example.app.123.456": 7]), .running(pid: 7))
        XCTAssertEqual(state(["application.com.example.app.9.9": 8, "application.com.example.app.123.456": 7]), .running(pid: 7),
                       "opened twice, the same one at every reading")
        XCTAssertEqual(state(["application.com.example.app.123.456": nil]), .enabled)
        let uuid = "01234567-89AB-CDEF-0123-456789ABCDEF"
        XCTAssertEqual(state(["application.com.example.app.123.456.\(uuid)": 7]), .running(pid: 7))
        for other in ["application.com.example.app.helper.123.456", "application.com.example.app.2.123.456", "application.com.example.apple.123.456",
                      "application.com.example.app.123", "com.example.app",
                      "application.com.example.app.helper.123.456.\(uuid)", "application.com.example.app.2.123.456.\(uuid)",
                      "application.com.example.app.123.\(uuid)", "application.com.example.app.\(uuid)", "application.com.example.app.\(uuid).123.456",
                      "application.com.example.app.123.456.helper", "application.com.example.app.123.456.", "application.com.example.app.123.456.\(uuid)0",
                      "application.com.example.app.123.456.\(uuid).7", "application.com.example.app.123.456.\(uuid.dropLast())"] {
            XCTAssertEqual(state([other: 7]), .enabled, other)
        }
    }

    func testOnlyTheDaemonWithTheBrokersLabelIsTattlesBroker() {
        let launchd = LaunchdReader.Result(items: [
            job(CaptureBroker.label, scope: .daemon, plist: "/Library/LaunchDaemons/\(CaptureBroker.label).plist"),
            job(CaptureBroker.label, scope: .userAgent),
            job("com.other.daemon", scope: .daemon),
        ], appleCount: 0, unreadable: [])
        let items = StartupSnapshot.build(launchd: launchd, loginItems: [], state: LaunchctlState(), signature: { _ in nil }).items
        XCTAssertEqual(items.filter(\.isCaptureBroker).map(\.launchdScope), [.daemon])
    }

    /// Plists in different folders can carry one label, and so can a plist that could not be
    /// read, through macOS's record of it, and a registered agent whose plist is inside its
    /// app. Each is its own row with its own id, the same at every reading; the label still
    /// keys its answer.
    func testRowsSharingALabelHaveTheirOwnIds() {
        let label = "com.acme.agent"
        let unreadable = URL(fileURLWithPath: "/Library/LaunchAgents/com.acme.copy.plist")
        let launchd = LaunchdReader.Result(items: [
            job(label, scope: .userAgent, plist: "/Users/username/Library/LaunchAgents/\(label).plist"),
            job(label, scope: .globalAgent),
            job(label, scope: .daemon, plist: "/Library/LaunchDaemons/\(label).plist"),
        ], appleCount: 0, unreadable: [.init(url: unreadable, scope: .globalAgent, reason: "x")])
        let records = [
            login("8.\(label)", name: "Acme", kind: .agent, url: unreadable.absoluteString, legacy: true),
            login("16.\(label)", name: "Acme Agent", kind: .agent, bundle: label),
        ]
        func build() -> [StartupItem] {
            StartupSnapshot.build(launchd: launchd, loginItems: records, state: LaunchctlState(), signature: { _ in nil }).items
        }
        let items = build()
        XCTAssertEqual(items.count, 5)
        XCTAssertEqual(items.map(\.id), [
            "/Users/username/Library/LaunchAgents/\(label).plist", "/Library/LaunchAgents/\(label).plist",
            "/Library/LaunchDaemons/\(label).plist", unreadable.path, "16.\(label)",
        ])
        XCTAssertEqual(Set(items.map(\.label)), [label])
        XCTAssertEqual(Set(items.map(\.explainKey)), [label])
        XCTAssertEqual(build().map(\.id), items.map(\.id))
    }

    /// macOS's record of a plist stands alone while the plist's folder cannot be read, and is
    /// joined to the plist when it can: one row by one id, so an open detail stays its item's.
    func testARowKeepsItsIdWhenMacOSsRecordJoinsItsPlist() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict><key>Label</key><string>com.acme.agent</string><key>Program</key><string>/x</string></dict></plist>
            """.utf8).write(to: folder.appending(path: "com.acme.agent.plist"))
        let joined = LaunchdReader(folders: [.userAgent: folder], appleFolders: []).read()
        let plist = try XCTUnwrap(joined.items.first).plistURL
        let record = login("8.com.acme.agent", name: "Acme", kind: .agent, url: plist.absoluteString, legacy: true)
        // macOS keeps the record of a plist whose label has since changed beside the new one's.
        let older = login("8.com.acme.launcher", name: "Acme", kind: .agent, url: plist.absoluteString, legacy: true)
        func ids(_ launchd: LaunchdReader.Result, _ records: [LoginItem]) -> [String] {
            StartupSnapshot.build(launchd: launchd, loginItems: records, state: LaunchctlState(), signature: { _ in nil }).items.map(\.id)
        }
        XCTAssertEqual(ids(joined, [record]), [plist.path])
        let unlisted = LaunchdReader.Result(items: [], appleCount: 0, unreadable: [.init(url: folder, scope: .userAgent, reason: "x", isFolder: true)])
        XCTAssertEqual(ids(unlisted, [record]), [folder.path, plist.path])
        XCTAssertEqual(ids(unlisted, [record, older]), [folder.path, plist.path, older.identifier], "an id is one row's")
        XCTAssertEqual(ids(joined, [record, older]), [plist.path])
    }

    func testStartupFactKeepsTheCertificateNameOutOfItsPromptValue() throws {
        let snapshot = StartupSnapshot.build(
            launchd: LaunchdReader.Result(items: [job("com.acme.updater")], appleCount: 0, unreadable: []),
            loginItems: [], state: LaunchctlState(),
            signature: { _ in CodeSignature(signer: .development, teamIdentifier: "ABCDE12345") })
        assertPromptValues(try XCTUnwrap(snapshot.items.first).facts, runsAs: false)
    }

    /// An ad hoc signature carries no publisher's team, so the team macOS's record names for
    /// the item says nothing of the code: it is a fact only when no signature was read.
    func testTheRecordsTeamIsAFactOnlyWhenNoSignatureWasRead() throws {
        let launchd = LaunchdReader.Result(items: [job("com.acme.updater")], appleCount: 0, unreadable: [])
        let record = login("8.com.acme.updater", name: "Acme Updater", kind: .agent, url: "file:///Library/LaunchAgents/com.acme.updater.plist",
                           team: "TEAM1", legacy: true)
        func team(_ signature: CodeSignature?) throws -> String? {
            let item = try XCTUnwrap(StartupSnapshot.build(launchd: launchd, loginItems: [record], state: LaunchctlState(), signature: { _ in signature }).items.first)
            return item.facts.first { $0.name == "Team" }?.value
        }
        XCTAssertNil(try team(CodeSignature(signer: .adHoc)))
        XCTAssertNil(try team(CodeSignature(signer: .unsigned)))
        XCTAssertEqual(try team(CodeSignature(signer: .developerID(name: "Acme"), teamIdentifier: "TEAM2")), "TEAM2")
        XCTAssertEqual(try team(nil), "TEAM1")
    }

    func testALaunchItemThatIsNotApplesNeverReadsAsApple() throws {
        let apple: (String) -> CodeSignature? = { _ in CodeSignature(signer: .apple, identifier: "com.apple.x", teamIdentifier: nil) }
        let snapshot = StartupSnapshot.build(
            launchd: LaunchdReader.Result(items: [job("local.sqlite", program: "/usr/bin/sqlite3")], appleCount: 0, unreadable: []),
            loginItems: [
                login("1.agent", name: "registered agent", kind: .agent, executable: "/usr/bin/sqlite3"),
                login("1.daemon", name: "registered daemon", kind: .daemon, executable: "/bin/ls"),
                login("1.helper", name: "Apple's helper", kind: .loginItemHelper, executable: "/System/Applications/Passwords.app/Contents/MacOS/x"),
            ],
            state: LaunchctlState(), signature: apple)

        let item = try XCTUnwrap(snapshot.items.first { $0.label == "local.sqlite" })
        XCTAssertEqual(item.signature?.signer, .launchItem(applesProgram: "sqlite3"))
        XCTAssertEqual(item.signature?.summary, "launch item, not signed")
        XCTAssertEqual(item.facts.first { $0.name == "Signed by" }?.value, "launch item, not signed")
        XCTAssertEqual(item.facts.first { $0.name == "Runs Apple's" }?.value, "sqlite3")
        XCTAssertFalse(item.facts.contains { $0.value == "Apple" })

        let background = snapshot.items(in: .background)
        XCTAssertEqual(background.first { $0.name == "registered agent" }?.signature?.signer, .launchItem(applesProgram: "sqlite3"))
        XCTAssertEqual(background.first { $0.name == "registered daemon" }?.signature?.signer, .launchItem(applesProgram: "ls"))
        XCTAssertEqual(background.first { $0.name == "Apple's helper" }?.signature?.signer, .apple, "no plist says what it runs")
    }

    func testALaunchItemThatChangesItsRootDoesNotNameTheProgram() throws {
        var rooted = job("local.rooted", program: "/bin/ls")
        rooted.rootDirectory = "/x"
        let snapshot = StartupSnapshot.build(
            launchd: LaunchdReader.Result(items: [rooted], appleCount: 0, unreadable: []),
            loginItems: [], state: LaunchctlState(),
            signature: { _ in CodeSignature(signer: .apple) })
        let item = try XCTUnwrap(snapshot.items.first)
        XCTAssertEqual(item.signature?.signer, .launchItem(applesProgram: nil))
        XCTAssertEqual(item.signature?.summary, "launch item, not signed")
        XCTAssertFalse(item.facts.contains { $0.name == "Runs Apple's" }, "the path does not say which file runs")
    }

    /// A copy of one of Apple's programs is signed, by Apple, and reads as Processes reads it:
    /// not part of macOS, with no shield of Apple's vouching, and known to the rules by the
    /// item's command line and the copy's code, not as Apple's program.
    func testALaunchItemRunningACopyOfApplesProgramReadsAsApplesOutsideMacOS() throws {
        let copy = "/Users/username/bin/sleep"
        let signed = CodeSignature(signer: .apple, identifier: "com.apple.sleep", teamIdentifier: "APPLE12345", codeHash: "abc")
        let snapshot = StartupSnapshot.build(
            launchd: LaunchdReader.Result(items: [job("local.sleeper", program: copy)], appleCount: 0, unreadable: []),
            loginItems: [login("1.agent", name: "registered", kind: .agent, executable: copy)], state: LaunchctlState(),
            signature: { $0 == copy ? signed : nil })
        for item in snapshot.items {
            XCTAssertEqual(item.signature?.signer, .appleElsewhere, item.name)
            XCTAssertEqual(item.signature?.summary, "Apple, outside macOS")
            XCTAssertEqual(item.signature?.isVouchedFor, false, "the grey slashed shield")
            XCTAssertEqual(item.facts.first { $0.name == "Signed by" }?.value, "Apple, outside macOS")
            XCTAssertFalse(item.facts.contains { $0.name == "Runs Apple's" })
            XCTAssertEqual(item.facts.first { $0.name == "Team" }?.value, "APPLE12345", "the copy's team, as Processes shows it")
            let identity = try XCTUnwrap(item.identity, item.name)
            XCTAssertTrue(identity.text.hasPrefix("command:"), "not Apple's identity: \(identity.text)")
            XCTAssertTrue(identity.text.hasSuffix(":abc"), "the copy's code")
        }
        XCTAssertEqual(snapshot.items.count, 2)

        var rooted = job("local.rooted", program: copy)
        rooted.rootDirectory = "/x"
        let chrooted = StartupSnapshot.build(
            launchd: LaunchdReader.Result(items: [rooted], appleCount: 0, unreadable: []),
            loginItems: [], state: LaunchctlState(), signature: { _ in signed })
        XCTAssertEqual(chrooted.items.first?.signature?.signer, .launchItem(applesProgram: nil), "the path does not say which file runs")
    }

    func testARegisteredItemAmongApplesDeveloperToolsReadsAsUnnamedCode() {
        let xcode = "/Applications/Xcode.app/Contents/Developer"
        let tools = "/Library/Developer/CommandLineTools"
        let snapshot = StartupSnapshot.build(
            launchd: LaunchdReader.Result(items: [], appleCount: 0, unreadable: []),
            loginItems: [
                login("1.app", name: "app", kind: .app, executable: "\(xcode)/Applications/App.app"),
                login("1.helper", name: "helper", kind: .loginItemHelper, executable: "\(tools)/usr/libexec/helper"),
                login("1.agent", name: "agent", kind: .agent, executable: "\(xcode)/usr/bin/agent"),
                login("1.extension", name: "extension", kind: .appExtension, executable: "\(xcode)/Library/X.appex"),
                login("1.publisher", name: "publisher", kind: .appExtension, executable: "\(tools)/Library/Y.appex"),
            ],
            state: LaunchctlState(),
            signature: { $0.hasSuffix("Y.appex") ? CodeSignature(signer: .developerID(name: "Acme")) : CodeSignature(signer: .apple) })
        for name in ["app", "helper", "agent", "extension"] {
            XCTAssertEqual(snapshot.items.first { $0.name == name }?.signature?.signer, .unnamed, name)
        }
        XCTAssertEqual(snapshot.items.first { $0.name == "publisher" }?.signature?.signer, .developerID(name: "Acme"))
    }

    func testARegisteredItemLinkedToOneOfApplesDeveloperToolsReadsAsUnnamedCode() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let tool = folder.appending(path: "Fake.xctoolchain/usr/bin/agent")
        try FileManager.default.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: tool)
        let link = folder.appending(path: "agent")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: tool)
        let snapshot = StartupSnapshot.build(
            launchd: LaunchdReader.Result(items: [], appleCount: 0, unreadable: []),
            loginItems: [login("1.agent", name: "agent", kind: .agent, executable: link.path)],
            state: LaunchctlState(),
            signature: { _ in CodeSignature(signer: .apple) })
        XCTAssertEqual(snapshot.items.first?.signature?.signer, .unnamed)
    }

    func testALaunchItemRunningAnotherPublishersProgramKeepsItsSigner() throws {
        let snapshot = StartupSnapshot.build(
            launchd: LaunchdReader.Result(items: [job("com.acme.updater")], appleCount: 0, unreadable: []),
            loginItems: [], state: LaunchctlState(),
            signature: { _ in CodeSignature(signer: .developerID(name: "Acme")) })
        let item = try XCTUnwrap(snapshot.items.first)
        XCTAssertEqual(item.signature?.signer, .developerID(name: "Acme"))
        XCTAssertFalse(item.facts.contains { $0.name == "Runs Apple's" })
    }

    func testLaunchctlOverrideAndNotLoaded() {
        let launchd = LaunchdReader.Result(items: [job("a"), job("b")], appleCount: 0, unreadable: [])
        var state = LaunchctlState()
        state.gui.overrides = ["a": true]
        let snapshot = StartupSnapshot.build(launchd: launchd, loginItems: [], state: state, signature: { _ in nil })
        XCTAssertEqual(snapshot.items.map(\.state), [.disabled, .notLoaded])
    }

    /// launchd follows its override over the plist's `Disabled`, and a job it has loaded runs
    /// whatever either says. `com.apple.ftp-proxy` has `Disabled` true, an `enabled` override
    /// and is loaded.
    func testWhatLaunchdHasLoadedWinsOverDisabled() {
        let launchd = LaunchdReader.Result(items: [
            job("plist-off-running", disabled: true), job("plist-off-idle", disabled: true),
            job("override-off-running"), job("override-on-unloaded", disabled: true),
            job("override-off-unloaded"), job("plist-off-unloaded", disabled: true),
        ], appleCount: 0, unreadable: [])
        var state = LaunchctlState()
        state.gui.services = ["plist-off-running": .init(pid: 9, lastExitStatus: nil), "plist-off-idle": .init(pid: nil, lastExitStatus: 0),
                               "override-off-running": .init(pid: 7, lastExitStatus: nil)]
        state.gui.overrides = ["plist-off-running": false, "override-off-running": true, "override-on-unloaded": false, "override-off-unloaded": true]
        let snapshot = StartupSnapshot.build(launchd: launchd, loginItems: [], state: state, signature: { _ in nil })
        XCTAssertEqual(snapshot.items.map(\.state), [
            .running(pid: 9), .idle(lastExitStatus: 0), .running(pid: 7), .notLoaded, .disabled, .disabled,
        ])
    }

    func testAJobInADomainLaunchctlCouldNotReadHasNoKnownState() {
        let launchd = LaunchdReader.Result(items: [job("loaded"), job("absent", disabled: true)], appleCount: 0, unreadable: [])
        var state = LaunchctlState()
        state.gui = LaunchctlState.domain("gui/501", printed: (status: 113, stdout: "", stderr: "Could not find domain\n"))
        let snapshot = StartupSnapshot.build(launchd: launchd, loginItems: [], state: state, signature: { _ in nil })
        let reason = "launchctl print gui/501 failed with status 113: Could not find domain"
        XCTAssertEqual(snapshot.items.map(\.state), [.unknown(reason: reason), .unknown(reason: reason)])
        XCTAssertTrue(snapshot.items[0].facts.contains(Fact(name: "Reason", value: reason)))

        XCTAssertEqual(LaunchctlState.domain("gui/501", printed: (status: 0, stdout: "", stderr: "")).unread, "launchctl print gui/501 listed no jobs")
        XCTAssertEqual(LaunchctlState.domain("gui/501", printed: nil).unread, "launchctl could not be started")
        let empty = LaunchctlState.domain("gui/501", printed: (status: 0, stdout: "gui/501 = {\n\tservices = {\n\t}\n}\n", stderr: ""))
        XCTAssertNil(empty.unread, "a domain with no jobs is read")
        XCTAssertEqual(empty.services, [:])
        let onlyDisabled = "gui/501 = {\n\tdisabled services = {\n\t\t\"a\" => disabled\n\t}\n}\n"
        XCTAssertEqual(LaunchctlState.domain("gui/501", printed: (status: 0, stdout: onlyDisabled, stderr: "")).unread,
                       "launchctl print gui/501 listed no jobs", "the disabled list is not the list of jobs")
    }

    /// An agent limited to the Background session loads in `user/<uid>`, not `gui/<uid>`.
    func testABackgroundAgentReadsTheUserDomain() throws {
        func agent(_ label: String, _ sessions: [String]) -> LaunchdItem {
            var item = job(label, plist: "/Library/LaunchAgents/\(label).plist")
            item.sessionTypes = sessions
            return item
        }
        let launchd = LaunchdReader.Result(items: [
            agent("background", ["Background"]), agent("aqua", ["Aqua"]), agent("plain", []), agent("both", ["Aqua", "Background"]),
            agent("only-gui-has-it", ["Background"]),
        ], appleCount: 0, unreadable: [])
        var state = LaunchctlState()
        state.user.services = ["background": .init(pid: 8, lastExitStatus: nil), "both": .init(pid: 9, lastExitStatus: nil), "aqua": .init(pid: 6, lastExitStatus: nil)]
        state.gui.services = ["only-gui-has-it": .init(pid: 7, lastExitStatus: nil), "plain": .init(pid: 5, lastExitStatus: nil)]
        let snapshot = StartupSnapshot.build(launchd: launchd, loginItems: [], state: state, signature: { _ in nil })
        XCTAssertEqual(snapshot.items.map(\.state), [
            .running(pid: 8), .notLoaded, .running(pid: 5), .running(pid: 9), .notLoaded,
        ], "each reads the domain its session type loads it in")
        XCTAssertEqual(snapshot.items.map(\.launchDomain), [.user, .gui, .gui, .user, .user],
                       "Load and Unload act where the job is, or where it would load")
    }

    /// An agent loads where its session types are the user's: `Aqua` in `gui/<uid>` and
    /// `Background` in `user/<uid>`. One limited to other sessions, the login window's, loads in
    /// neither, so Load is not offered.
    func testAnAgentLimitedToTheLoginWindowOffersNoLoad() throws {
        func row(_ sessions: [String], state: LaunchctlState = LaunchctlState()) throws -> StartupItem {
            var item = job("com.acme.agent")
            item.sessionTypes = sessions
            return try XCTUnwrap(StartupSnapshot.build(launchd: .init(items: [item], appleCount: 0, unreadable: []), loginItems: [], state: state,
                                                       signature: { _ in nil }).items.first)
        }
        let limited = [["LoginWindow"]: "login window only", ["StandardIO"]: "ssh sessions only", ["LoginWindow", "StandardIO"]: "login window and ssh only"]
        let cases: [(sessions: [String], load: LaunchDomain?)] = [
            (["LoginWindow"], nil), (["StandardIO"], nil), (["LoginWindow", "StandardIO"], nil),
            ([], .gui), (["Aqua"], .gui), (["Background"], .user), (["Aqua", "Background"], .gui),
            (["LoginWindow", "Aqua"], .gui), (["LoginWindow", "Background"], .user),
        ]
        for (sessions, load) in cases {
            let row = try row(sessions)
            XCTAssertEqual(row.state.text, limited[sessions] ?? "not loaded", "\(sessions)")
            XCTAssertEqual(row.offersLoad, load != nil, "\(sessions)")
            if let load { XCTAssertEqual(row.launchDomain, load, "\(sessions)") }
        }

        var state = LaunchctlState()
        state.gui.services = ["com.acme.agent": .init(pid: 5, lastExitStatus: nil)]
        XCTAssertEqual(try row(["LoginWindow", "Background"], state: state).state, .notLoaded, "not its domain")
        XCTAssertEqual(try row(["LoginWindow"], state: state).state, .running(pid: 5), "what launchd has loaded is shown")
        XCTAssertFalse(try row([], state: state).offersLoad, "loaded already")
    }

    /// An agent limited to the login window, to ssh sessions or to both says so and why nothing
    /// more is known, in place of `not loaded`, which is all launchd's answer for the user's
    /// domains can say of it. What launchd does say of it comes first: loaded, disabled, or a
    /// domain not read.
    func testAnAgentLimitedToSessionsTattleCannotSeeSaysSo() throws {
        func row(_ sessions: [String], scope: LaunchdItem.Scope = .globalAgent, disabled: Bool = false,
                 state: LaunchctlState = LaunchctlState()) throws -> StartupItem {
            var item = job("com.acme.agent", scope: scope, disabled: disabled)
            item.sessionTypes = sessions
            return try XCTUnwrap(StartupSnapshot.build(launchd: .init(items: [item], appleCount: 0, unreadable: []), loginItems: [], state: state,
                                                       signature: { _ in nil }).items.first)
        }
        func reason(_ row: StartupItem) -> String? { row.facts.first { $0.name == "Reason" }?.value }
        let limits = [
            (["LoginWindow"], "login window only", "It loads only at the login window, where Tattle cannot see whether it is running"),
            (["StandardIO"], "ssh sessions only", "It loads only in ssh sessions, where Tattle cannot see whether it is running"),
            (["StandardIO", "LoginWindow"], "login window and ssh only",
             "It loads only at the login window and in ssh sessions, where Tattle cannot see whether it is running"),
        ]
        for scope in [LaunchdItem.Scope.globalAgent, .userAgent] {
            for (sessions, text, why) in limits {
                let limited = try row(sessions, scope: scope)
                XCTAssertEqual(limited.state.text, text)
                XCTAssertEqual(reason(limited), why)
                XCTAssertFalse(limited.state.isActive)
                XCTAssertFalse(limited.offersLoad)
            }
        }
        for sessions in [[], ["Aqua"], ["Background"], ["LoginWindow", "Aqua"], ["StandardIO", "Background"]] {
            let other = try row(sessions)
            XCTAssertEqual(other.state, .notLoaded, "\(sessions)")
            XCTAssertNil(reason(other), "\(sessions)")
        }
        XCTAssertEqual(try row(["LoginWindow"], scope: .daemon).state, .notLoaded, "the key is an agent's")

        XCTAssertEqual(try row(["StandardIO"], scope: .daemon).state, .notLoaded, "the key is an agent's")

        XCTAssertEqual(try row(["LoginWindow"], disabled: true).state, .disabled)
        XCTAssertEqual(try row(["StandardIO"], disabled: true).state, .disabled)
        XCTAssertEqual(try row(["LoginWindow"], state: .init(gui: .init(overrides: ["com.acme.agent": true]))).state, .disabled)
        XCTAssertEqual(try row(["LoginWindow"], state: .init(gui: .init(unread: "x"))).state, .unknown(reason: "x"))
        for service in [LaunchctlState.Service(pid: 5, lastExitStatus: nil), .init(pid: nil, lastExitStatus: 0)] {
            let loaded = try row(["LoginWindow"], state: .init(gui: .init(services: ["com.acme.agent": service])))
            XCTAssertEqual(loaded.state, service.pid.map { .running(pid: $0) } ?? .idle(lastExitStatus: 0))
            let held = try row(["LoginWindow"], state: .init(gui: .init(services: ["com.acme.agent": service], jobPaths: ["com.acme.agent": "/x/other.plist"])))
            XCTAssertEqual(held.state.text, "login window only", "another plist's job is not this one")
        }
    }

    /// An agent an app registered whose plist limits it so reads as any such agent does, not
    /// `on`. Its switches and what launchd has loaded come first.
    func testARegisteredAgentLimitedToSessionsTattleCannotSeeSaysSo() throws {
        let limits = [(["LoginWindow"], "login window only", "at the login window"), (["StandardIO"], "ssh sessions only", "in ssh sessions"),
                      (["LoginWindow", "StandardIO"], "login window and ssh only", "at the login window and in ssh sessions")]
        for (sessions, text, place) in limits {
            let plist: [String: Any] = ["Label": "com.example.launcher", "BundleProgram": "Contents/Resources/ExampleLauncher", "LimitLoadToSessionType": sessions]
            let records = try registered(plist: plist).records
            let limited = try row(records)
            XCTAssertEqual(limited.state.text, text)
            XCTAssertEqual(limited.facts.first { $0.name == "Reason" }?.value, "It loads only \(place), where Tattle cannot see whether it is running")
            XCTAssertEqual(limited.trigger, "\(place), by its app")
            XCTAssertEqual(limited.whyHere(gone: false), "It runs \(place), by its app. It belongs to Example.")
            XCTAssertFalse(limited.state.isActive)

            for (enabled, allowed, expected) in [(true, false, StartupItem.State.off), (false, true, .notTurnedOn)] {
                var off = records
                (off[1].enabled, off[1].allowed) = (enabled, allowed)
                XCTAssertEqual(try row(off).state, expected)
                XCTAssertEqual(try row(off).trigger, "\(place), by its app")
            }
            for (pid, expected) in [(5, StartupItem.State.running(pid: 5)), (nil, .idle(lastExitStatus: nil))] as [(Int32?, StartupItem.State)] {
                let loaded = try row(records, state: .init(gui: .init(services: ["com.example.launcher": .init(pid: pid, lastExitStatus: nil)])))
                XCTAssertEqual(loaded.state, expected)
                XCTAssertEqual(loaded.trigger, "at login, by its app")
                XCTAssertEqual(loaded.whyHere(gone: false), "It runs at login, by its app. It belongs to Example.")
            }
            let daemon = try registered(.daemon, plist: plist).records
            XCTAssertEqual(try row(daemon).state, .enabled, "the key is an agent's")
        }
    }

    /// An agent limited to the login window runs there, not at the user's login: its row, `When`
    /// and "Why it is probably here" say so, beside its other triggers. One disabled says that
    /// it is, and one launchd shows loaded in the user's session what its plist says.
    func testAnAgentLimitedToOtherSessionsSaysWhereItRuns() throws {
        func row(_ sessions: [String], triggers: [Trigger] = [.atLoad], disabled: Bool = false,
                 state: LaunchctlState = LaunchctlState()) throws -> StartupItem {
            var item = job("com.acme.agent", scope: .globalAgent, triggers: triggers, disabled: disabled)
            item.sessionTypes = sessions
            return try XCTUnwrap(StartupSnapshot.build(launchd: .init(items: [item], appleCount: 0, unreadable: []), loginItems: [], state: state,
                                                       signature: { _ in nil }).items.first)
        }
        let limits = [(["LoginWindow"], "at the login window"), (["StandardIO"], "in ssh sessions"),
                      (["LoginWindow", "StandardIO"], "at the login window and in ssh sessions")]
        let january = Calendar.current.monthSymbols[0]
        let listed = Trigger.CalendarEntry(minute: 0, hour: 3, month: 1), daily = Trigger.CalendarEntry(minute: 30, hour: 10)
        // What follows the place in the row, and in the sentence.
        let cases: [(triggers: [Trigger], when: String, sentence: String)] = [
            ([.atLoad], "", ""),
            ([.atLoad, .keepAlive], ", kept running", ", kept running"),
            ([.interval(seconds: 3600)], ", every hour", ", every hour"),
            ([.keepAlive, .watchPaths(["/a"])], ", kept running, when /a changes", ", kept running, when /a changes"),
            ([.calendar([listed])], ", set for \(january), 03:00", ", and is set for \(january), 03:00"),
            ([.atLoad, .calendar([daily, listed]), .onDemand], ", daily at 10:30; set for \(january), 03:00, on demand",
             ", daily at 10:30, on demand, and is set for \(january), 03:00"),
        ]
        for (sessions, place) in limits {
            for (triggers, when, sentence) in cases {
                let limited = try row(sessions, triggers: triggers)
                XCTAssertEqual(limited.trigger, place + when)
                let fact = try XCTUnwrap(limited.facts.first { $0.name == "When" })
                XCTAssertEqual(fact.value, place + when)
                XCTAssertEqual(limited.triggerParts.map(\.text).joined(), place + when)
                XCTAssertEqual(limited.whyHere(gone: false), "It runs \(place)\(sentence).")
            }
            XCTAssertEqual(try row(sessions, disabled: true).trigger, place)
            XCTAssertEqual(try row(sessions).whyHere(gone: true), "It ran \(place).")
            XCTAssertEqual(try row(sessions, state: .init(gui: .init(unread: "x"))).whyHere(gone: false), "It runs \(place).")
            XCTAssertEqual(try row(sessions, disabled: true).whyHere(gone: false), "It is disabled, so macOS does not start it.")
            for pid in [5, nil] as [Int32?] {
                let loaded = LaunchctlState(gui: .init(services: ["com.acme.agent": .init(pid: pid, lastExitStatus: nil)]))
                XCTAssertEqual(try row(sessions, state: loaded).whyHere(gone: false), "It runs at login.")
                XCTAssertEqual(try row(sessions, triggers: [.atLoad, .keepAlive], state: loaded).trigger, "at login, kept running")
            }
        }
        for sessions in [[], ["Aqua"], ["Background"], ["LoginWindow", "Aqua"]] {
            XCTAssertEqual(try row(sessions).whyHere(gone: false), "It runs at login.", "\(sessions)")
            XCTAssertEqual(try row(sessions).trigger, "at login", "\(sessions)")
        }
    }

    func testAnOverrideIsReadFromTheJobsOwnDomain() {
        var item = job("background")
        item.sessionTypes = ["Background"]
        var state = LaunchctlState()
        state.gui.overrides = ["background": true]
        XCTAssertEqual(StartupSnapshot.build(launchd: .init(items: [item], appleCount: 0, unreadable: []), loginItems: [], state: state, signature: { _ in nil }).items.map(\.state), [.notLoaded])
        state.user.overrides = ["background": true]
        XCTAssertEqual(StartupSnapshot.build(launchd: .init(items: [item], appleCount: 0, unreadable: []), loginItems: [], state: state, signature: { _ in nil }).items.map(\.state), [.disabled])
    }

    /// An agent and a daemon can share a label: each is a job of its own domain, and the
    /// state of one says nothing of the other.
    func testEachDomainAnswersForItsOwnJobs() {
        let launchd = LaunchdReader.Result(items: [
            job("com.shared"), job("com.shared", scope: .globalAgent, plist: "/Library/LaunchAgents/other.plist"),
            job("com.shared", scope: .daemon, plist: "/Library/LaunchDaemons/com.shared.plist"),
            job("com.off", scope: .daemon, plist: "/Library/LaunchDaemons/com.off.plist"),
        ], appleCount: 0, unreadable: [])
        var state = LaunchctlState()
        state.gui.services = ["com.shared": .init(pid: 5, lastExitStatus: nil), "com.helper": .init(pid: 11, lastExitStatus: nil)]
        state.gui.overrides = ["com.off": true]
        state.gui.jobPaths = ["com.shared": "/Library/LaunchAgents/com.shared.plist"]
        state.system.overrides = ["com.shared": true]
        let snapshot = StartupSnapshot.build(launchd: launchd, loginItems: [
            login("16.com.helper", name: "Helper", kind: .daemon, url: "file:///x/com.helper.plist", bundle: "com.helper", allowed: true),
            login("8.com.helper", name: "Helper agent", kind: .agent, url: "file:///x/com.helper.agent.plist", bundle: "com.helper", allowed: true),
        ], state: state, signature: { _ in nil })
        XCTAssertEqual(snapshot.items.prefix(4).map(\.state), [.running(pid: 5), .notLoaded, .disabled, .notLoaded])
        XCTAssertEqual(snapshot.items.first { $0.name == "Helper agent" }?.state, .running(pid: 11))
        XCTAssertEqual(snapshot.items.first { $0.name == "Helper" }?.state, .enabled, "the daemon's domain has no such job running")
    }

    /// launchd holds one job per label in a domain. When two plists carry the label, the job is
    /// the one launchd says it loaded from; the other row is not loaded and offers no Load
    /// launchd would refuse. When launchd does not say, neither row reads as running.
    func testOnlyThePlistLaunchdLoadedFromReadsAsLoaded() throws {
        let label = "com.acme.agent"
        let a = "/Users/username/Library/LaunchAgents/a.plist", b = "/Library/LaunchAgents/b.plist"
        let launchd = LaunchdReader.Result(items: [
            job(label, scope: .userAgent, plist: a), job(label, scope: .globalAgent, plist: b),
            job(label, scope: .daemon, plist: "/Library/LaunchDaemons/\(label).plist"), job("com.alone"),
        ], appleCount: 0, unreadable: [])
        XCTAssertEqual(launchd.sharedLabels, [.gui: [label]], "an agent and a daemon are in different domains")
        func rows(loadedFrom path: String?, disabled: Bool = false) -> [StartupItem] {
            var state = LaunchctlState()
            state.gui.services = [label: .init(pid: 5, lastExitStatus: nil), "com.alone": .init(pid: 6, lastExitStatus: nil)]
            state.gui.jobPaths = path.map { [label: $0] } ?? [:]
            if disabled { state.gui.overrides = [label: true] }
            return StartupSnapshot.build(launchd: launchd, loginItems: [], state: state, signature: { _ in nil }).items
        }

        let fromB = rows(loadedFrom: b)
        XCTAssertEqual(fromB.map(\.state), [.notLoaded, .running(pid: 5), .notLoaded, .running(pid: 6)])
        XCTAssertEqual(fromB.map(\.labelHeldBy), [b, nil, nil, nil])
        XCTAssertEqual(fromB[0].facts.last, Fact(name: "Label held by", value: b, inPrompt: false))
        let prompt = Prompt.build(instructions: "", request: ExplainRequest(kind: .launchItem, key: fromB[0].explainKey, facts: fromB[0].facts),
                                  redactor: .addressesOnly)
        XCTAssertFalse(prompt.contains("Label held by"), "launchd's text stays on the page")
        XCTAssertFalse(prompt.contains(b))
        XCTAssertEqual(rows(loadedFrom: a).map(\.state).prefix(2), [.running(pid: 5), .notLoaded])

        let unknown = rows(loadedFrom: nil)
        XCTAssertEqual(unknown.prefix(2).map(\.state.text), ["state not known", "state not known"])
        XCTAssertFalse(unknown.contains { $0.label == label && $0.state.isActive })

        let submitted = rows(loadedFrom: "(submitted by Acme[42])")
        XCTAssertEqual(submitted.prefix(2).map(\.state), [.notLoaded, .notLoaded])
        XCTAssertEqual(submitted.prefix(2).map(\.labelHeldBy), ["(submitted by Acme[42])", "(submitted by Acme[42])"])
        XCTAssertEqual(rows(loadedFrom: b, disabled: true)[0].state, .disabled, "the override is the label's, whoever holds it")
    }

    /// A job can be loaded from a plist outside the listed folders under a listed plist's
    /// label: it is not that row's job. When launchd does not say where the job came from, the
    /// one plist that carries the label is taken as its own.
    func testAJobLoadedFromAPlistOutsideTheFoldersIsNotTheRows() throws {
        let launchd = LaunchdReader.Result(items: [
            job("com.acme.agent"), job("com.acme.daemon", scope: .daemon, plist: "/Library/LaunchDaemons/com.acme.daemon.plist"),
        ], appleCount: 0, unreadable: [])
        func rows(loadedFrom agent: String?, _ daemon: String?) -> [StartupItem] {
            var state = LaunchctlState()
            state.gui.services = ["com.acme.agent": .init(pid: 5, lastExitStatus: nil)]
            state.gui.jobPaths["com.acme.agent"] = agent
            state.system.services = ["com.acme.daemon": .init(pid: 6, lastExitStatus: nil)]
            state.system.jobPaths["com.acme.daemon"] = daemon
            return StartupSnapshot.build(launchd: launchd, loginItems: [], state: state, signature: { _ in nil }).items
        }
        let others = rows(loadedFrom: "/Users/username/other.plist", "(submitted by Acme[42])")
        XCTAssertEqual(others.map(\.state), [.notLoaded, .notLoaded])
        XCTAssertEqual(others.map(\.labelHeldBy), ["/Users/username/other.plist", "(submitted by Acme[42])"])
        XCTAssertFalse(others[0].offersLoad, "launchd would refuse it")

        for own in [rows(loadedFrom: "/Library/LaunchAgents/com.acme.agent.plist", "/Library/LaunchDaemons/com.acme.daemon.plist"),
                    rows(loadedFrom: nil, nil)] {
            XCTAssertEqual(own.map(\.state), [.running(pid: 5), .running(pid: 6)])
            XCTAssertEqual(own.map(\.labelHeldBy), [nil, nil])
        }
    }

    /// An empty plist's label is its file's name, and launchd loads nothing from it: a job
    /// beside it with that label is the only one, and has its state whether or not launchd says
    /// where it came from.
    func testAnEmptyPlistSharesNoLabel() {
        let launchd = LaunchdReader.Result(items: [
            job("com.acme.agent"), job("com.acme.agent", plist: "/Users/username/Library/LaunchAgents/com.acme.agent.plist", placeholder: true),
        ], appleCount: 0, unreadable: [])
        XCTAssertEqual(launchd.sharedLabels, [:])
        var state = LaunchctlState()
        state.gui.services = ["com.acme.agent": .init(pid: 5, lastExitStatus: nil)]
        let items = StartupSnapshot.build(launchd: launchd, loginItems: [], state: state, signature: { _ in nil }).items
        XCTAssertEqual(items.map(\.state), [.running(pid: 5), .placeholder])
    }

    /// A plist only root can read still runs as a job: its row stays in its group, saying so.
    func testAPlistThatCannotBeReadIsARowOfItsGroup() throws {
        let url = URL(fileURLWithPath: "/Library/LaunchDaemons/com.acme.helper.plist")
        let launchd = LaunchdReader.Result(items: [], appleCount: 0, unreadable: [
            .init(url: url, scope: .daemon, reason: "Tattle has no permission to read this file"),
        ])
        let snapshot = StartupSnapshot.build(launchd: launchd, loginItems: [], state: LaunchctlState(), signature: { _ in nil })
        let row = try XCTUnwrap(snapshot.items(in: .daemons).first)
        XCTAssertEqual(row.name, "com.acme.helper")
        XCTAssertEqual(row.state.text, "could not be read")
        XCTAssertEqual(row.plistURL, url)
        XCTAssertEqual(row.launchdScope, .daemon)
        XCTAssertFalse(row.canExplain, "Tattle knows only the file's name")
        let facts = Dictionary(uniqueKeysWithValues: row.facts.map { ($0.name, $0.value) })
        XCTAssertEqual(facts["Reason"], "Tattle has no permission to read this file")
        XCTAssertEqual(facts["Plist"], url.path)
        XCTAssertNil(row.identity)
    }

    /// A startup item's program, plist and watched paths are known whole, so each is sent
    /// without the folders under a home: a client's or a cloud drive's name.
    func testAStartupItemsPathsGoOutWithoutTheirFolders() throws {
        let folder = "/Users/username/Library/CloudStorage/GoogleDrive-name@example.com/My Drive/Client Acme"
        let job = job("com.acme.sync", program: "\(folder)/bin/sync", plist: "/Users/username/Library/LaunchAgents/com.acme.sync.plist",
                      triggers: [.atLoad, .watchPaths(["\(folder)/inbox", "/etc/hosts"])])
        let snapshot = StartupSnapshot.build(launchd: .init(items: [job], appleCount: 0, unreadable: []), loginItems: [], state: LaunchctlState(), signature: { _ in nil })
        let item = try XCTUnwrap(snapshot.items.first)
        let shown = Dictionary(item.facts.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(shown["When"], "at login, when \(folder)/inbox, /etc/hosts change", "the panel shows them whole")
        XCTAssertEqual(shown["Runs"], "\(folder)/bin/sync --run")

        let redactor = Redactor(home: "/Users/username", username: "username", machineNames: [])
        let sent = Prompt.build(instructions: "x", request: ExplainRequest(kind: .launchItem, key: item.explainKey, facts: item.facts), redactor: redactor)
        for word in ["name@example.com", "GoogleDrive", "My Drive", "Acme"] { XCTAssertFalse(sent.contains(word), sent) }
        XCTAssertTrue(sent.contains(#"{"name":"Runs","value":"<home>/Library/CloudStorage/<folders>/sync (1 argument, not sent)"}"#), sent)
        XCTAssertTrue(sent.contains(#"{"name":"When","value":"at login, when <home>/Library/CloudStorage/<folders>/inbox, /etc/hosts change"}"#), sent)
        XCTAssertTrue(sent.contains(#"{"name":"Plist","value":"<home>/Library/LaunchAgents/com.acme.sync.plist"}"#), sent)
    }

    /// A watched folder that is a disk or an account, under a Volumes or a Users folder in the
    /// home, goes out as the placeholder a path in any text gets.
    func testAWatchedDiskOrAccountUnderTheHomeGoesOutAsAPlaceholder() throws {
        let job = job("com.acme.sync", triggers: [.watchPaths(["/Users/username/Volumes/ClientNAS", "/Users/username/Users/someone"])])
        let snapshot = StartupSnapshot.build(launchd: .init(items: [job], appleCount: 0, unreadable: []), loginItems: [], state: LaunchctlState(), signature: { _ in nil })
        let item = try XCTUnwrap(snapshot.items.first)
        let redactor = Redactor(home: "/Users/username", username: "username", machineNames: [])
        let sent = Prompt.build(instructions: "x", request: ExplainRequest(kind: .launchItem, key: item.explainKey, facts: item.facts), redactor: redactor)
        XCTAssertTrue(sent.contains(#"{"name":"When","value":"when <home>/Volumes/<volume>, <home>/Users/<other-user> change"}"#), sent)
    }

    /// A plist's author picks how many paths its job watches. Each is held apart from the
    /// words around it, so none is searched for, and the prompt takes time in proportion to
    /// them.
    func testAPromptForManyWatchedPathsTakesTimeInProportionToThem() throws {
        let redactor = Redactor(home: "/Users/username", username: "username", machineNames: [])
        try assertTimeGrowsInProportion(from: 500, input: { count -> ExplainRequest in
            let watched = (0..<count).map { "/Users/username/Clients/Acme \($0)/inbox/item \($0)" }
            let snapshot = StartupSnapshot.build(launchd: .init(items: [job("com.acme.sync", triggers: [.watchPaths(watched)])], appleCount: 0, unreadable: []),
                                                 loginItems: [], state: LaunchctlState(), signature: { _ in nil })
            let item = try XCTUnwrap(snapshot.items.first)
            return ExplainRequest(kind: .launchItem, key: item.explainKey, facts: item.facts)
        }, { request in
            XCTAssertTrue(Prompt.build(instructions: "x", request: request, redactor: redactor).contains("<home>/<folders>/item 0"))
        })
    }

    /// Whatever is in a folder that cannot be listed is unknown: the group says so.
    func testAFolderThatCannotBeListedIsARowOfItsGroup() throws {
        let url = URL(fileURLWithPath: "/Library/LaunchDaemons")
        let launchd = LaunchdReader.Result(items: [], appleCount: 0, unreadable: [.init(url: url, scope: .daemon, reason: "why", isFolder: true)])
        let snapshot = StartupSnapshot.build(launchd: launchd, loginItems: [], state: LaunchctlState(), signature: { _ in nil })
        let row = try XCTUnwrap(snapshot.items(in: .daemons).first)
        XCTAssertEqual(row.name, "LaunchDaemons")
        XCTAssertEqual(row.state.text, "could not be listed")
        XCTAssertEqual(row.plistURL, url)
        XCTAssertNil(row.launchdScope, "a folder has no job to load or unload")
        XCTAssertFalse(row.canExplain)
        let facts = Dictionary(uniqueKeysWithValues: row.facts.map { ($0.name, $0.value) })
        XCTAssertEqual(facts["Reason"], "why")
        XCTAssertEqual(facts["Folder"], url.path)
        XCTAssertNil(facts["Plist"])
    }

    /// With Full Disk Access macOS has a record for every plist in these folders. The row is
    /// still the unreadable plist's, in its group, and takes what the record knows.
    func testAnUnreadablePlistMacOSRegisteredStaysInItsGroupWithWhatTheRecordKnows() throws {
        let url = URL(fileURLWithPath: "/Library/LaunchDaemons/com.acme.helper.plist")
        let launchd = LaunchdReader.Result(items: [], appleCount: 0, unreadable: [.init(url: url, scope: .daemon, reason: "x")])
        let signed = CodeSignature(signer: .developerID(name: "Acme"), teamIdentifier: "TEAM1")
        let snapshot = StartupSnapshot.build(launchd: launchd, loginItems: [
            login("16.com.acme.helper", name: "Acme Helper", kind: .daemon, url: url.absoluteString, executable: "/usr/bin/x",
                  developer: "Acme Inc", team: "TEAM1", legacy: true),
        ], state: LaunchctlState(), signature: { $0 == "/usr/bin/x" ? signed : nil })
        XCTAssertEqual(snapshot.items.count, 1, "the record is not a second row")
        let row = try XCTUnwrap(snapshot.items(in: .daemons).first)
        XCTAssertEqual(row.name, "Acme Helper")
        XCTAssertEqual(row.state, .unreadable(reason: "x"))
        XCTAssertEqual(row.program, "/usr/bin/x")
        XCTAssertEqual(row.signature, signed)
        XCTAssertEqual(row.developer, "Acme Inc")
        XCTAssertNil(row.trigger, "the plist says when it runs, and it was not read")
        XCTAssertEqual(row.plistURL, url)
        XCTAssertEqual(row.launchdScope, .daemon)
        XCTAssertTrue(row.isLoginItem)
        XCTAssertTrue(row.canExplain, "the record says what runs")
    }

    /// An answer is filed under the job's label, the key the row has once the plist is
    /// readable. A legacy record has no bundle identifier: it keeps the label after its type.
    func testAnUnreadablePlistIsKeyedByTheLabelMacOSRecorded() {
        let url = URL(fileURLWithPath: "/Library/LaunchDaemons/com.acme.helper.plist")
        let launchd = LaunchdReader.Result(items: [], appleCount: 0, unreadable: [.init(url: url, scope: .daemon, reason: "x")])
        func key(_ records: [LoginItem]) -> String? {
            StartupSnapshot.build(launchd: launchd, loginItems: records, state: LaunchctlState(), signature: { _ in nil }).items(in: .daemons).first?.explainKey
        }
        XCTAssertEqual(key([login("16.com.acme.helper", name: "Acme", kind: .daemon, url: url.absoluteString, legacy: true)]), "com.acme.helper")
        XCTAssertEqual(key([login("16.com.acme.helper", name: "Acme", kind: .daemon, url: url.absoluteString, bundle: "com.acme.job", legacy: true)]), "com.acme.job")
        XCTAssertEqual(key([]), url.path, "with no record, the file is all there is")
    }

    /// A legacy record whose plist the reader did not find is keyed like one whose plist it
    /// could not read: by the label, not by the record's type-numbered identifier.
    func testARecordWithNoPlistIsKeyedByItsLabel() {
        func key(_ record: LoginItem) -> String? {
            StartupSnapshot.build(launchd: LaunchdReader.Result(items: [], appleCount: 0, unreadable: []), loginItems: [record],
                                  state: LaunchctlState(), signature: { _ in nil }).items.first?.explainKey
        }
        XCTAssertEqual(key(login("8.com.acme.agent", name: "Acme", kind: .agent, legacy: true)), "com.acme.agent")
        XCTAssertEqual(key(login("8.com.acme.agent", name: "Acme", kind: .agent, bundle: "com.acme.job", legacy: true)), "com.acme.job")
        XCTAssertEqual(key(login("2.com.acme.app", name: "Acme", kind: .app, bundle: "com.acme.app")), "com.acme.app")
    }

    /// macOS keeps its record of a plist for a while after the plist is deleted: nothing is left
    /// to start, so there is no row. The row stays while launchd still has the job, or when
    /// whether it has it or whether the plist is there is not known.
    func testTheRecordOfADeletedPlistIsNoRow() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let locked = folder.appending(path: "locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: folder)
        }
        func rows(_ plist: URL, _ kind: LoginItem.Kind = .agent, legacy: Bool = true, state: LaunchctlState = LaunchctlState()) -> Int {
            let record = login("8.com.acme.agent", name: "Acme", kind: kind, url: plist.absoluteString, legacy: legacy)
            return StartupSnapshot.build(launchd: .init(items: [], appleCount: 0, unreadable: []), loginItems: [record], state: state,
                                         signature: { _ in nil }).items.count
        }
        let deleted = folder.appending(path: "com.acme.agent.plist")
        XCTAssertEqual(rows(deleted), 0)
        XCTAssertEqual(rows(deleted, .daemon), 0)
        XCTAssertEqual(rows(deleted, legacy: false), 1, "its app registered it: the record is the item")

        let job = ["com.acme.agent": LaunchctlState.Service(pid: 5, lastExitStatus: nil)]
        XCTAssertEqual(rows(deleted, state: LaunchctlState(gui: .init(services: job))), 1)
        XCTAssertEqual(rows(deleted, state: LaunchctlState(user: .init(services: job))), 1)
        XCTAssertEqual(rows(deleted, state: LaunchctlState(system: .init(services: job))), 0, "a daemon's job is not the agent's")
        XCTAssertEqual(rows(deleted, .daemon, state: LaunchctlState(system: .init(services: job))), 1)
        XCTAssertEqual(rows(deleted, state: LaunchctlState(gui: .init(unread: "x"))), 1)

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        XCTAssertEqual(rows(locked.appending(path: "com.acme.agent.plist")), 1, "refused, not gone")
        try Data().write(to: deleted)
        XCTAssertEqual(rows(deleted), 1)
    }

    /// The row of a deleted plist whose job still runs says so, whatever System Settings allows:
    /// the job is found by the label that keeps the row, which a legacy record has only in its
    /// identifier. A job launchd loaded from another plist is that plist's.
    func testTheRecordOfADeletedPlistReadsAsItsRunningJob() {
        let plist = "/Library/LaunchAgents/\(UUID().uuidString).plist"
        func state(_ kind: LoginItem.Kind = .agent, bundle: String? = nil, allowed: Bool = true, in state: LaunchctlState) -> StartupItem.State? {
            let record = login("8.com.acme.agent", name: "Acme", kind: kind, url: "file://" + plist, bundle: bundle, allowed: allowed, legacy: true)
            return StartupSnapshot.build(launchd: .init(items: [], appleCount: 0, unreadable: []), loginItems: [record], state: state,
                                         signature: { _ in nil }).items.first?.state
        }
        let domain = LaunchctlState.Domain(services: ["com.acme.agent": .init(pid: 5, lastExitStatus: nil)])
        for allowed in [true, false] {
            XCTAssertEqual(state(allowed: allowed, in: .init(gui: domain)), .running(pid: 5), "allowed \(allowed)")
            XCTAssertEqual(state(allowed: allowed, in: .init(user: domain)), .running(pid: 5), "allowed \(allowed)")
            XCTAssertEqual(state(.daemon, allowed: allowed, in: .init(system: domain)), .running(pid: 5), "allowed \(allowed)")
        }
        XCTAssertEqual(state(bundle: "com.acme.agent", in: .init(gui: domain)), .running(pid: 5), "a label the record names")

        var loadedFrom = domain
        loadedFrom.jobPaths = ["com.acme.agent": plist]
        XCTAssertEqual(state(in: .init(gui: loadedFrom)), .running(pid: 5))
        loadedFrom.jobPaths = ["com.acme.agent": "/Library/LaunchAgents/com.acme.other.plist"]
        XCTAssertEqual(state(in: .init(gui: loadedFrom)), .running(pid: 5), "a plist with no row of its own")
    }

    /// launchd is asked which plist the job of a deleted plist's label came from, as it is for
    /// the listed plists' labels: the plist that has it now need not be a listed one.
    func testTheLabelsOfDeletedPlistsAreAskedAfterToo() {
        let gone = "file:///Library/LaunchAgents/\(UUID().uuidString).plist", there = "file:///bin/ls"
        let records = [
            login("8.com.acme.gone", name: "a", kind: .agent, url: gone, legacy: true),
            login("16.com.acme.gone.daemon", name: "b", kind: .daemon, url: gone, legacy: true),
            login("8.com.acme.there", name: "c", kind: .agent, url: there, legacy: true),
            login("8.com.acme.registered", name: "d", kind: .agent, url: gone),
            login("2.com.acme.app", name: "e", kind: .app, url: gone, bundle: "com.acme.app"),
        ]
        let listed = LaunchdReader.Result(items: [job("com.acme.listed")], appleCount: 0, unreadable: [])
        XCTAssertEqual(listed.labels(with: records), [.gui: ["com.acme.listed", "com.acme.gone"], .user: ["com.acme.gone"], .system: ["com.acme.gone.daemon"]])
        XCTAssertEqual(listed.labels(with: []), [.gui: ["com.acme.listed"]])
    }

    /// The rows a snapshot has when launchd's one job of `com.acme.agent`, with pid 5, came from
    /// `path`: each as its plist's file name, or its label, and its state.
    private func rows(_ records: [LoginItem], listed: [LaunchdItem] = [], unreadable: [LaunchdReader.Unreadable] = [], path: String?,
                      in domain: WritableKeyPath<LaunchctlState, LaunchctlState.Domain> = \.gui,
                      _ change: (inout LaunchctlState) -> Void = { _ in }) -> [String] {
        var state = LaunchctlState()
        state[keyPath: domain].services = ["com.acme.agent": .init(pid: 5, lastExitStatus: nil)]
        state[keyPath: domain].jobPaths = path.map { ["com.acme.agent": $0] } ?? [:]
        change(&state)
        return StartupSnapshot.build(launchd: .init(items: listed, appleCount: 0, unreadable: unreadable), loginItems: records, state: state,
                                     signature: { _ in nil }).items.map { "\($0.plistURL?.lastPathComponent ?? $0.label): \($0.state.text)" }
    }

    /// macOS's record of a plist of the label `com.acme.agent`.
    private func record(_ plist: String, _ kind: LoginItem.Kind = .agent, identifier: String = "8.com.acme.agent") -> LoginItem {
        login(identifier, name: "Acme", kind: kind, url: URL(fileURLWithPath: plist).absoluteString, bundle: "com.acme.agent", legacy: true)
    }

    /// One row at most shows a job. Where launchd does not name the plist it came from, a listed
    /// plist of the label comes first, then an item an app registered under it, then a plist
    /// that is there, then the first of the deleted ones.
    func testOneRowAtMostShowsTheJobOfALabelDeletedPlistsHad() throws {
        let gone = record("/Library/LaunchAgents/gone.plist"), second = record("/Library/LaunchAgents/second.plist", identifier: "8.com.acme.second")
        let here = job("com.acme.agent", plist: "/Library/LaunchAgents/here.plist"), other = job("com.acme.agent", plist: "/Library/LaunchAgents/other.plist")
        for path in [nil, "(submitted by Acme[42])"] {
            XCTAssertEqual(rows([gone, second], path: path), ["gone.plist: running, pid 5", "second.plist: on"])
            XCTAssertEqual(rows([second, gone], path: path), ["second.plist: running, pid 5", "gone.plist: on"])
        }
        XCTAssertEqual(rows([gone], listed: [here], path: nil), ["here.plist: running, pid 5", "gone.plist: on"])
        XCTAssertEqual(rows([gone, second], listed: [here], path: nil), ["here.plist: running, pid 5", "gone.plist: on", "second.plist: on"])
        XCTAssertEqual(rows([gone], listed: [here], path: "(submitted by Acme[42])"), ["here.plist: not loaded", "gone.plist: on"])
        XCTAssertEqual(rows([gone], listed: [here, other], path: nil), ["here.plist: state not known", "other.plist: state not known", "gone.plist: on"])
        let daemon = job("com.acme.agent", scope: .daemon, plist: "/Library/LaunchDaemons/here.plist")
        XCTAssertEqual(rows([record("/Library/LaunchDaemons/gone.plist", .daemon)], listed: [daemon], path: nil, in: \.system), ["here.plist: running, pid 5", "gone.plist: on"])
        XCTAssertEqual(rows([gone], listed: [daemon], path: nil), ["here.plist: not loaded", "gone.plist: running, pid 5"], "a daemon's label is another job's")

        // launchd says of an agent its app registered only that the system submitted it.
        let registered = login("8.com.acme.registered", name: "Acme", kind: .agent, bundle: "com.acme.agent")
        let helper = login("4.com.acme.agent", name: "Acme", kind: .loginItemHelper, bundle: "com.acme.agent")
        for item in [registered, helper] {
            for path in [nil, "(submitted by smd.1)"] {
                XCTAssertEqual(rows([gone, item], path: path), ["gone.plist: on", "com.acme.agent: running, pid 5"])
            }
        }

        // A plist that is there, in no folder Tattle lists.
        let there = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".plist")
        try Data().write(to: there)
        defer { try? FileManager.default.removeItem(at: there) }
        let kept = record(there.path, identifier: "8.com.acme.there")
        XCTAssertEqual(rows([gone, kept], path: nil), ["gone.plist: on", "\(there.lastPathComponent): running, pid 5"])
        XCTAssertEqual(rows([kept], listed: [here], path: nil), ["here.plist: running, pid 5", "\(there.lastPathComponent): on"])
    }

    /// The job of a deleted plist that launchd still has loaded and is not running reads as any
    /// loaded job does, whatever System Settings allows. While the plist is there, or may be,
    /// the row keeps to the switch.
    func testTheRecordOfADeletedPlistReadsAsItsIdleJob() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let plist = folder.appending(path: "com.acme.agent.plist")
        func state(_ kind: LoginItem.Kind = .agent, status: Int32? = nil, allowed: Bool = true,
                   in domain: WritableKeyPath<LaunchctlState, LaunchctlState.Domain> = \.gui) -> StartupItem.State? {
            let record = login("8.com.acme.agent", name: "Acme", kind: kind, url: plist.absoluteString, allowed: allowed, legacy: true)
            var state = LaunchctlState()
            state[keyPath: domain].services = ["com.acme.agent": .init(pid: nil, lastExitStatus: status)]
            return StartupSnapshot.build(launchd: .init(items: [], appleCount: 0, unreadable: []), loginItems: [record], state: state,
                                         signature: { _ in nil }).items.first?.state
        }
        for allowed in [true, false] {
            XCTAssertEqual(state(allowed: allowed), .idle(lastExitStatus: nil), "allowed \(allowed)")
            XCTAssertEqual(state(status: 1, allowed: allowed, in: \.user), .idle(lastExitStatus: 1), "allowed \(allowed)")
            XCTAssertEqual(state(.daemon, status: 0, allowed: allowed, in: \.system), .idle(lastExitStatus: 0), "allowed \(allowed)")
        }
        try Data().write(to: plist)
        XCTAssertEqual(state(), .enabled)
        XCTAssertEqual(state(allowed: false), .off)
    }

    /// A deleted plist's record has no row only when the plist launchd says the job came from
    /// has one of its own. Otherwise the job would be in no row: the record's shows it.
    func testADeletedPlistsRecordGoesOnlyWhenTheJobsPlistHasARow() throws {
        let gone = record("/Library/LaunchAgents/gone.plist"), second = record("/Library/LaunchAgents/second.plist", identifier: "8.com.acme.second")
        let here = job("com.acme.agent", plist: "/Library/LaunchAgents/here.plist")
        XCTAssertEqual(rows([gone, second], listed: [here], path: here.plistURL.path), ["here.plist: running, pid 5"])
        XCTAssertEqual(rows([gone, second], path: "/Library/LaunchAgents/second.plist"), ["second.plist: running, pid 5"])
        let daemon = job("com.acme.agent", scope: .daemon, plist: "/Library/LaunchDaemons/here.plist")
        XCTAssertEqual(rows([record("/Library/LaunchDaemons/gone.plist", .daemon)], listed: [daemon], path: daemon.plistURL.path, in: \.system), ["here.plist: running, pid 5"])
        let unread = LaunchdReader.Unreadable(url: here.plistURL, scope: .userAgent, reason: "x")
        XCTAssertEqual(rows([gone], unreadable: [unread], path: here.plistURL.path), ["here.plist: could not be read"])

        // A plist that has no row.
        XCTAssertEqual(rows([gone], path: "/x/elsewhere.plist"), ["gone.plist: running, pid 5"])
        XCTAssertEqual(rows([gone, second], path: "/x/elsewhere.plist"), ["gone.plist: running, pid 5", "second.plist: on"])
        XCTAssertEqual(rows([gone], listed: [here], path: "/x/elsewhere.plist"), ["here.plist: not loaded", "gone.plist: running, pid 5"])
        let folder = LaunchdReader.Unreadable(url: URL(fileURLWithPath: "/Library/LaunchAgents"), scope: .globalAgent, reason: "x", isFolder: true)
        XCTAssertEqual(rows([gone], unreadable: [folder], path: here.plistURL.path), ["LaunchAgents: could not be listed", "gone.plist: running, pid 5"])

        // The user's other domain can have a job of the label too, or not be read.
        XCTAssertEqual(rows([gone], listed: [here], path: here.plistURL.path) { state in
            state.user.services = ["com.acme.agent": .init(pid: 6, lastExitStatus: nil)]
            state.user.jobPaths = ["com.acme.agent": "/Library/LaunchAgents/gone.plist"]
        }, ["here.plist: running, pid 5", "gone.plist: running, pid 6"])
        XCTAssertEqual(rows([gone], listed: [here], path: here.plistURL.path) { $0.user.unread = "x" }, ["here.plist: running, pid 5", "gone.plist: on"])

        // A plist that is there, in no folder Tattle lists, has the row of its record.
        let there = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".plist")
        try Data().write(to: there)
        defer { try? FileManager.default.removeItem(at: there) }
        let real = try XCTUnwrap(realpath(there.path, nil).map { resolved in defer { free(resolved) }; return String(cString: resolved) })
        XCTAssertEqual(rows([gone, record(there.path, identifier: "8.com.acme.there")], path: real), ["\(there.lastPathComponent): running, pid 5"])
    }

    /// launchd names the file it loaded with every link resolved, which a deleted link, or a
    /// folder deleted with its plist, no longer leads to.
    func testTheJobOfADeletedPlistThatWasReachedThroughALinkHasARow() throws {
        let fileManager = FileManager.default
        let folder = fileManager.temporaryDirectory.appending(path: UUID().uuidString)
        let agents = folder.appending(path: "agents"), link = folder.appending(path: "link")
        try fileManager.createDirectory(at: agents.appending(path: "acme"), withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: folder) }
        try fileManager.createSymbolicLink(at: link, withDestinationURL: agents)
        func real(_ url: URL) throws -> String {
            try XCTUnwrap(realpath(url.path, nil).map { resolved in defer { free(resolved) }; return String(cString: resolved) })
        }

        let target = folder.appending(path: "target.plist"), linked = agents.appending(path: "linked.plist")
        try Data().write(to: target)
        try fileManager.createSymbolicLink(at: linked, withDestinationURL: target)
        let loaded = try real(linked)
        try fileManager.removeItem(at: linked)
        XCTAssertEqual(rows([record(linked.path)], path: loaded), ["linked.plist: running, pid 5"], "the target is there")
        try fileManager.removeItem(at: target)
        XCTAssertEqual(rows([record(linked.path)], path: loaded), ["linked.plist: running, pid 5"], "and is not")

        let inside = link.appending(path: "acme/inside.plist")
        try Data().write(to: inside)
        let named = try real(inside)
        try fileManager.removeItem(at: agents.appending(path: "acme"))
        XCTAssertEqual(rows([record(inside.path)], path: named), ["inside.plist: running, pid 5"])
        XCTAssertEqual(rows([record("/x/first.plist", identifier: "8.com.acme.first"), record(inside.path)], path: named), ["inside.plist: running, pid 5"],
                       "its own record shows it, not the first")
    }

    /// Only an item its app registered runs by its app: a record of a plist says no such thing.
    func testARecordOfAPlistDoesNotRunByItsApp() throws {
        for (kind, plain) in [(LoginItem.Kind.agent, "at login"), (.daemon, "at boot")] {
            func row(legacy: Bool) throws -> StartupItem {
                try self.row([login("8.com.acme.job", name: "Acme", kind: kind, url: legacy ? "file:///bin/ls" : nil, legacy: legacy)])
            }
            XCTAssertEqual(try row(legacy: true).trigger, plain)
            XCTAssertEqual(try row(legacy: true).whyHere(gone: false), "It runs \(plain).")
            XCTAssertEqual(try row(legacy: false).trigger, plain + ", by its app")
        }
    }

    /// A legacy record of a kind Tattle does not list gives no row of its own.
    func testARecordOfAnUnknownKindDoesNotHideAnUnreadablePlist() {
        let url = URL(fileURLWithPath: "/Library/LaunchAgents/com.acme.agent.plist")
        let launchd = LaunchdReader.Result(items: [], appleCount: 0, unreadable: [.init(url: url, scope: .globalAgent, reason: "x")])
        let snapshot = StartupSnapshot.build(launchd: launchd, loginItems: [
            login("64.com.acme.agent", name: "Acme", kind: .other(type: 0x40), url: url.absoluteString, legacy: true),
        ], state: LaunchctlState(), signature: { _ in nil })
        XCTAssertEqual(snapshot.items(in: .globalAgents).map(\.state), [.unreadable(reason: "x")])
    }

    /// macOS keeps the record of a plist whose label has since changed beside the record for
    /// the new label. The job takes the record that carries its label, and neither is a
    /// second row.
    func testTwoRecordsForOnePlistAreOneRowNamedByTheRecordWithTheJobsLabel() throws {
        let url = "file:///Library/LaunchAgents/com.acme.agent.plist"
        let launchd = LaunchdReader.Result(items: [job("com.acme.agent", scope: .globalAgent)], appleCount: 0, unreadable: [])
        let stale = login("8.com.acme.launcher", name: "Acme Launcher", kind: .agent, url: url, developer: "Acme Old", legacy: true)
        let current = login("8.com.acme.agent", name: "Acme Agent", kind: .agent, url: url, developer: "Acme Inc", legacy: true)
        for records in [[stale, current], [current, stale]] {
            let snapshot = StartupSnapshot.build(launchd: launchd, loginItems: records, state: LaunchctlState(), signature: { _ in nil })
            XCTAssertEqual(snapshot.items.count, 1, "neither record is a second row")
            let row = try XCTUnwrap(snapshot.items(in: .globalAgents).first)
            XCTAssertEqual(row.label, "com.acme.agent")
            XCTAssertEqual(row.name, "Acme Agent")
            XCTAssertEqual(row.developer, "Acme Inc")
            XCTAssertTrue(row.isLoginItem)
        }
        // With no record under the job's label, the first one names it.
        let snapshot = StartupSnapshot.build(launchd: launchd, loginItems: [stale], state: LaunchctlState(), signature: { _ in nil })
        XCTAssertEqual(snapshot.items.map(\.name), ["Acme Launcher"])
    }

    func testThisMachineBuilds() throws {
        // Without Full Disk Access the app builds from the launchd jobs alone, and so does this.
        let loginItems: [LoginItem]
        do {
            loginItems = try LoginItemsDatabase.readCurrent().items
        } catch LoginItemsDatabase.ReadError.cannotList(_), LoginItemsDatabase.ReadError.noDatabase {
            loginItems = []
        }
        let cache = SignatureCache()
        let snapshot = StartupSnapshot.build(
            launchd: LaunchdReader().read(), loginItems: loginItems,
            state: LaunchctlState.read(), signature: cache.signature(at:))
        XCTAssertFalse(snapshot.items.isEmpty)
        XCTAssertEqual(Set(snapshot.items.map(\.id)).count, snapshot.items.count, "ids are unique")
        XCTAssertTrue(snapshot.items.contains { $0.signature != nil }, "signatures are read")
    }

    /// Where one argument ends and the next begins is part of what runs: a shell given
    /// `/x/job --dry-run` as its code does not run what it runs given `/x/job` and an argument.
    func testALinesIdentityTellsWhereItsWordsEnd() throws {
        let apple: (String) -> CodeSignature? = { _ in CodeSignature(signer: .apple, identifier: "com.apple.sh") }
        let whole = try XCTUnwrap(identity("/bin/sh", ["-c", "/x/job --dry-run"], reading: apple))
        XCTAssertNotEqual(whole, try identity("/bin/sh", ["-c", "/x/job", "--dry-run"], reading: apple))
        XCTAssertNotEqual(whole, try identity("/bin/sh", ["-c /x/job", "--dry-run"], reading: apple))
        XCTAssertEqual(whole, try identity("/bin/sh", ["-c", "/x/job --dry-run"], reading: apple))
        // Answers are kept under these: the hash of the words joined by spaces.
        XCTAssertEqual(try identity("/bin/sh", ["-c", "/x/job", "--dry-run"], reading: apple),
                       CodeIdentity.command("/bin/sh -c /x/job --dry-run", file: "/x/job"))
        let unsigned: (String) -> CodeSignature? = { _ in CodeSignature(signer: .unsigned) }
        XCTAssertEqual(try identity("/x/My Agent", [], reading: unsigned), CodeIdentity.command("/x/My Agent", file: "/x/My Agent"))
    }

    /// A space in the program's own path is in no argument: such a line reads as it did
    /// joined by spaces, and the answers kept under that identity stay its own.
    func testALineWhoseOnlySpacesAreInItsProgramsPathKeepsItsIdentity() throws {
        let unsigned: (String) -> CodeSignature? = { _ in CodeSignature(signer: .unsigned) }
        let program = "/Library/Application Support/Vendor/agent"
        XCTAssertEqual(try identity(program, ["--daemon", "-v"], reading: unsigned), CodeIdentity.command("\(program) --daemon -v", file: program))
        XCTAssertNotEqual(try identity(program, ["--name", "My Agent"], reading: unsigned), CodeIdentity.command("\(program) --name My Agent", file: program),
                          "an argument with a space still tells where the words end")
        XCTAssertNotEqual(try identity(program, ["--name", "My Agent"], reading: unsigned), try identity(program, ["--name", "My", "Agent"], reading: unsigned))
    }

    private func identity(_ program: String, _ arguments: [String], reading: @escaping (String) -> CodeSignature?) throws -> CodeIdentity? {
        var item = job("a", program: program)
        item.arguments = arguments
        let snapshot = StartupSnapshot.build(launchd: LaunchdReader.Result(items: [item], appleCount: 0, unreadable: []), loginItems: [],
                                             state: LaunchctlState(), signature: reading)
        return try XCTUnwrap(snapshot.items.first).identity
    }

    /// An answer goes with one version of the code. A line that holds its code is that
    /// version; one that does not say where its code is has none to keep an answer for.
    func testALaunchItemIsKnownByItsLineOnlyWhenItsLineHoldsItsCode() throws {
        let apple: (String) -> CodeSignature? = { CodeSignature(signer: .apple, identifier: "com.apple." + URL(fileURLWithPath: $0).lastPathComponent) }
        let elsewhere: [(String, [String])] = [
            ("/usr/bin/env", ["-S", "/x/job"]),
            ("/usr/bin/env", ["./job"]),
            ("/bin/sh", []),
            ("/usr/bin/python3", ["-m", "pkg"]),
            ("/usr/bin/java", ["-cp", "/x", "Main"]),
            ("/usr/bin/java", ["-m", "pkg"]),
            ("/usr/bin/php", ["-S", "localhost:80"]),
            ("/usr/bin/node", ["--run", "serve"]),
            ("/usr/bin/node", ["."]),
            ("/usr/bin/make", []),
        ]
        for (program, arguments) in elsewhere {
            XCTAssertNil(try identity(program, arguments, reading: apple), "\(program) \(arguments)")
        }
        let held: [(String, [String])] = [
            ("/bin/sh", ["-c", "echo"]),
            ("/usr/bin/python3", ["-c", "pass"]),
            ("/usr/bin/perl", ["-e", "1"]),
            ("/usr/bin/php", ["-r", "1;"]),
            ("/usr/bin/node", ["--eval", "1"]),
            ("/usr/bin/osascript", ["-e", "1"]),
            ("/usr/bin/awk", ["{print}"]),
            ("/usr/bin/nohup", ["/bin/sh", "-c", "echo"]),
        ]
        for (program, arguments) in held {
            XCTAssertEqual(try identity(program, arguments, reading: apple), CodeIdentity.command(([program] + arguments).joined(separator: " ")), "\(program) \(arguments)")
        }
    }

    /// A shell's code that starts by running a file holds only that file's name: the answer is
    /// for the file as it was, and goes when the file changes. Code whose first word the shell
    /// rewrites, or does not find by that path, stays known by the line alone.
    func testInlineCodeThatStartsByRunningAFileIsKnownByThatFilesContentToo() throws {
        let apple: (String) -> CodeSignature? = { CodeSignature(signer: .apple, identifier: "com.apple." + URL(fileURLWithPath: $0).lastPathComponent) }
        let calls: [(String, [String])] = [
            ("/bin/sh", ["-c", "/x/agent"]),
            ("/bin/sh", ["-c", "/x/agent --daemon"]),
            ("/bin/sh", ["-c", "/x/agent && /x/other"]),
            ("/bin/bash", ["-ec", "/x/agent"]),
            ("/bin/zsh", ["-c", "/x/agent", "name"]),
            ("/usr/bin/nohup", ["/bin/sh", "-c", "/x/agent"]),
        ]
        for (program, arguments) in calls {
            let identity = try XCTUnwrap(try identity(program, arguments, reading: apple), "\(program) \(arguments)")
            XCTAssertEqual(identity.contentFile, "/x/agent", "\(program) \(arguments)")
            XCTAssertTrue(identity.text.hasPrefix("command:"), "still the line's: \(identity.text)")
        }
        XCTAssertEqual(try identity("/bin/sh", ["-c", "/x/agent"], reading: apple), CodeIdentity.command("/bin/sh -c /x/agent", file: "/x/agent"))

        let lineOnly: [(String, [String])] = [
            ("/bin/sh", ["-c", "cd /x && ./agent"]),
            ("/bin/sh", ["-c", "exec /x/agent"]),
            ("/bin/sh", ["-c", "$HOME/agent"]),
            ("/bin/sh", ["-c", "/x/$NAME"]),
            ("/bin/sh", ["-c", "/x/agent;/x/other"]),
            ("/bin/sh", ["-c", "'/x/my agent'"]),
            ("/bin/sh", ["-c", "/x/my\\ agent"]),
            ("/bin/sh", ["-c", "/x/agent*"]),
            ("/bin/sh", ["-c", "/x/agents/"]),
            ("/bin/sh", ["-c", "-e", "/x/agent"]),
            // One of Apple's programs where macOS installs them is not pinned to one build.
            ("/bin/sh", ["-c", "/bin/sleep 100"]),
            ("/bin/sh", ["-c", "/usr/bin/sudo -n /x/agent"]),
            ("/usr/bin/python3", ["-c", "/x/agent"]),
            ("/usr/bin/perl", ["-e", "/x/agent"]),
        ]
        for (program, arguments) in lineOnly {
            let identity = try XCTUnwrap(try identity(program, arguments, reading: apple), "\(program) \(arguments)")
            XCTAssertNil(identity.contentFile, "\(program) \(arguments)")
        }

        var rooted = job("a", program: "/bin/sh")
        rooted.arguments = ["-c", "/x/agent"]
        rooted.rootDirectory = "/jail"
        let item = try XCTUnwrap(StartupSnapshot.build(launchd: LaunchdReader.Result(items: [rooted], appleCount: 0, unreadable: []), loginItems: [],
                                                       state: LaunchctlState(), signature: apple).items.first)
        XCTAssertNil(item.identity?.contentFile, "under another root the path names another file")
        XCTAssertEqual(item.signature?.signer, .unnamed)
    }

    /// Only macOS installs a program in those folders, and an update rebuilds it: the line says
    /// all there is. A copy elsewhere keeps Apple's signature and is a file like any other.
    func testALaunchItemRunningOneOfApplesProgramsIsNotPinnedToOneBuild() throws {
        func signed(_ hash: String) -> (String) -> CodeSignature? {
            { _ in CodeSignature(signer: .apple, identifier: "com.apple.sleep", codeHash: hash) }
        }
        XCTAssertEqual(try identity("/bin/sleep", ["100"], reading: signed("aa")), CodeIdentity.command("/bin/sleep 100"))
        XCTAssertEqual(try identity("/bin/sleep", ["100"], reading: signed("bb")), CodeIdentity.command("/bin/sleep 100"))
        XCTAssertNotEqual(try identity("/Users/x/sleep", ["100"], reading: signed("aa")), try identity("/Users/x/sleep", ["100"], reading: signed("bb")))
    }

    func testARegisteredItemRunningOneOfApplesProgramsIsNotPinnedToOneBuild() throws {
        func identity(_ item: LoginItem, _ hash: String) throws -> CodeIdentity? {
            let snapshot = StartupSnapshot.build(launchd: LaunchdReader.Result(items: [], appleCount: 0, unreadable: []), loginItems: [item],
                                                 state: LaunchctlState(),
                                                 signature: { _ in CodeSignature(signer: .apple, identifier: "com.apple.x", codeHash: hash) })
            return try XCTUnwrap(snapshot.items.first).identity
        }
        for item in [login("1.agent", name: "agent", kind: .agent, executable: "/usr/sbin/x"),
                     login("1.helper", name: "helper", kind: .loginItemHelper, executable: "/System/Applications/Passwords.app/Contents/MacOS/x")] {
            XCTAssertEqual(try identity(item, "aa"), try identity(item, "bb"), item.name)
            XCTAssertNil(try identity(item, "aa")?.contentFile, item.name)
        }
        let copy = login("1.copy", name: "copy", kind: .agent, executable: "/Users/x/agent")
        XCTAssertNotEqual(try identity(copy, "aa"), try identity(copy, "bb"))
    }

    func testStateText() {
        XCTAssertEqual(StartupItem.State.running(pid: 3).text, "running, pid 3")
        XCTAssertEqual(StartupItem.State.idle(lastExitStatus: 0).text, "not running")
        XCTAssertEqual(StartupItem.State.idle(lastExitStatus: -9).text, "not running, last exit -9")
        XCTAssertTrue(StartupItem.State.enabled.isActive)
        XCTAssertFalse(StartupItem.State.off.isActive)
    }
}
