import Foundation

/// One row of the Startup tab: a launchd job, a login item, or both joined.
struct StartupItem: Equatable, Sendable, Identifiable {
    enum Group: Int, CaseIterable, Sendable {
        case loginItems, background, userAgents, globalAgents, daemons, extensions

        var title: String {
            switch self {
            case .loginItems: "Open at login"
            case .background: "Allowed in the background"
            case .userAgents: LaunchdItem.Scope.userAgent.title
            case .globalAgents: LaunchdItem.Scope.globalAgent.title
            case .daemons: LaunchdItem.Scope.daemon.title
            case .extensions: "App extensions"
            }
        }

        var description: String {
            switch self {
            case .loginItems: "Apps in System Settings' Open at Login list, added by you or by the app itself."
            case .background: "Helpers, agents and background refresh that apps registered; System Settings lists them under Allow in the Background by app."
            case .userAgents: "Jobs in your Library/LaunchAgents: run as you when you log in, usually installed by apps you use."
            case .globalAgents: "Jobs in /Library/LaunchAgents: run for whoever logs in, installed with an administrator password."
            case .daemons: "Jobs in /Library/LaunchDaemons: run as root from boot, logged in or not."
            case .extensions: "Spotlight importers, Quick Look and other extensions, Dock tile plug-ins: run when macOS needs them, not at startup."
            }
        }
    }

    enum State: Equatable, Sendable {
        case running(pid: Int32)
        case idle(lastExitStatus: Int32?)
        case notLoaded
        /// An agent whose plist limits it to sessions Tattle cannot read, so whether it is
        /// running is not known.
        case limited(to: LaunchdItem.SessionLimit)
        case disabled
        /// An empty plist.
        case placeholder
        /// A login item System Settings allows (a helper or an agent its app registered also
        /// needs its app to have turned it on), or one System Settings does not allow.
        case enabled, off
        /// A login item its app has not turned on: it does not run, whatever System Settings allows.
        case notTurnedOn
        /// A plist Tattle could not read: launchd may still run the job.
        case unreadable(reason: String)
        /// A folder Tattle could not list: launchd may still run the jobs in it.
        case unlisted(reason: String)
        /// launchd's domain could not be read, so whether the job is loaded is not known.
        case unknown(reason: String)

        var text: String {
            switch self {
            case .running(let pid): "running, pid \(pid)"
            case .idle(let status?) where status != 0: "not running, last exit \(status)"
            case .idle: "not running"
            case .notLoaded: "not loaded"
            case .limited(let limit): limit.text
            case .disabled: "disabled"
            case .placeholder: "empty file, nothing runs"
            case .enabled: "on"
            case .off, .notTurnedOn: "off"
            case .unreadable: "could not be read"
            case .unlisted: "could not be listed"
            case .unknown: "state not known"
            }
        }

        /// Whether launchd has the job loaded.
        var isLoaded: Bool {
            switch self {
            case .running, .idle: true
            default: false
            }
        }

        var isActive: Bool {
            switch self {
            case .running, .enabled: true
            default: false
            }
        }
    }

    /// Unique among the rows and the same at every reading: the plist's path, also when only
    /// macOS's record names the plist, or for any other login item the identifier of its record.
    /// A label is not: two plists can carry one, and so can a login item and a plist it was not
    /// joined to.
    var id: String
    /// The launchd label, or a login item's bundle id; the plist's path when nothing names it.
    var label: String
    var group: Group
    var name: String
    /// What runs: the program, or the app.
    var program: String?
    var arguments: [String] = []
    /// When it runs; nil when nothing says.
    var trigger: String?
    /// `trigger` in parts, with each file or folder launchd watches for the job held whole.
    var triggerParts: [Fact.Part] = []
    /// `trigger` apart, when it lists a schedule without saying when that starts the job
    /// (`Trigger.sentenceParts`): what is set, and what the rest says of when the item runs.
    struct ListedSchedule: Equatable, Sendable {
        var set: String
        var runs: String?
    }
    var listedSchedule: ListedSchedule?
    var state: State
    var signature: CodeSignature?
    /// What says which version of the code its command line reaches this is.
    var codeVersion: LaunchedVersion = .unknown
    /// The developer macOS's record names. Nil, as the team is, for a job whose line runs no
    /// file it names (`CodeSignature.started`): the record is of the file at that path.
    var developer: String?
    /// The team macOS's record names: a fact only when no signature was read, which would say
    /// whose code it is itself.
    var teamIdentifier: String?
    /// The app this item belongs to, for helpers and registered agents.
    var parent: String?
    var plistURL: URL?
    /// Managed in System Settings, Login Items.
    var isLoginItem: Bool
    var launchdScope: LaunchdItem.Scope?
    /// Where Load and Unload act.
    var launchDomain = LaunchDomain.gui
    /// What launchd says the loaded job of this label came from, when that is not this plist:
    /// another plist's path, or what submitted a job that has none. launchd refuses to load
    /// this plist while that job holds the label.
    var labelHeldBy: String?
    /// Whether launchd loads this plist's job in one of the user's domains.
    var loadsForUser = false

    /// Whether launchd would load this plist in the user's domains now.
    var offersLoad: Bool { state == .notLoaded && labelHeldBy == nil && loadsForUser }

    var runs: String? { program.map { ([$0] + arguments).joined(separator: " ") } }

    /// The knowledge-base key: the launchd label, or the bundle id for an app.
    var explainKey: String { label }

    /// Tattle's own daemon, the one system job Tattle removes (ADR-0003). An agent that
    /// carries its label is someone else's job.
    var isCaptureBroker: Bool { label == CaptureBroker.label && launchdScope == .daemon }

    var isUnlistedFolder: Bool {
        if case .unlisted = state { return true }
        return false
    }

    /// Of a file Tattle could not read it knows only the name, unless macOS's record says
    /// what runs: otherwise there is nothing to ask a model.
    var canExplain: Bool {
        switch state {
        case .unreadable: program != nil
        case .unlisted: false
        default: true
        }
    }

    /// What tells this item's code from another's of its label (`CodeIdentity`): its
    /// publisher's signature, else its command line. `signature` is of the code the line
    /// reaches, and `program` its first word, which can be a wrapper: only a team says whose
    /// code it is whichever file that is. Apple's team on a copy outside macOS says only who
    /// made the file, so the line and the copy's code are the identity. Nil when the line
    /// does not say where its code is.
    var identity: CodeIdentity? {
        if signature?.teamIdentifier != nil, signature?.signer != .appleElsewhere,
           let published = CodeIdentity.of(signature, path: program) { return published }
        guard let program else { return nil }
        let line = Self.identityLine([program] + arguments)
        switch codeVersion {
        case .line: return CodeIdentity.command(line)
        case .file(let file): return CodeIdentity.command(line, codeHash: signature?.codeHash, file: file)
        case .unknown: return nil
        }
    }

    /// The words of a line as its identity holds them, so that two ways to split its arguments
    /// differ: joined by NUL, which no argument can hold, when an argument has a space in it.
    /// Joined by spaces otherwise, as `runs` is: answers are kept under the identities that
    /// gives, and a space in the program's own path ("/Library/Application Support/...") is
    /// common enough that such a line keeps its own.
    private static func identityLine(_ words: [String]) -> String {
        words.joined(separator: words.dropFirst().contains { $0.contains(" ") } ? "\0" : " ")
    }

    /// The app's sentence that opens "Why it is probably here": when it runs, or what keeps it
    /// from running, and the app it belongs to. In the past tense once it is gone.
    func whyHere(gone: Bool) -> String {
        let (be, does) = gone ? ("was", "did") : ("is", "does")
        let when = switch state {
        case .disabled: "It \(be) disabled, so macOS \(does) not start it."
        case .off: "It \(be) switched off in System Settings, so it \(does) not run."
        case .notTurnedOn: "Its app \(gone ? "had" : "has") not turned it on, so it \(does) not run."
        case .placeholder: "Its file \(be) empty, so nothing \(gone ? "ran" : "runs")."
        case .unreadable, .unlisted: "Tattle could not read its file, so when it runs is not known."
        default:
            if let listedSchedule {
                "It " + (listedSchedule.runs.map { "\(gone ? "ran" : "runs") \($0), and " } ?? "") + "\(be) set for \(listedSchedule.set)."
            } else {
                trigger.map { "It \(gone ? "ran" : "runs") \($0)." } ?? "Nothing says when it runs."
            }
        }
        guard let parent else { return when }
        return when + " It \(gone ? "belonged" : "belongs") to \(parent)."
    }

    /// Deterministic facts sent with an explain request and shown in the detail view.
    var facts: [Fact] {
        var facts: [Fact] = []
        if let program, let runs {
            // Arguments can carry tokens, addresses and paths: the model gets only their count.
            let count = arguments.count == 1 ? "1 argument" : "\(arguments.count) arguments"
            facts.append(Fact(name: "Runs", value: runs, promptParts: [.path(program)] + (arguments.isEmpty ? [] : [.text(" (\(count), not sent)")])))
        }
        facts.append(Fact(name: "When", value: trigger ?? "unknown", promptParts: triggerParts))
        facts.append(Fact(name: "State", value: state.text))
        switch state {
        case .unreadable(let reason), .unlisted(let reason), .unknown(let reason): facts.append(Fact(name: "Reason", value: reason))
        case .limited(let limit):
            facts.append(Fact(name: "Reason", value: "It loads only \(limit.place), where Tattle cannot see whether it is running"))
        default: break
        }
        if let signature {
            facts.append(.signedBy(signature))
            if case .launchItem(let program?) = signature.signer { facts.append(Fact(name: "Runs Apple's", value: program)) }
            if let team = signature.teamIdentifier { facts.append(Fact(name: "Team", value: team)) }
        } else if let teamIdentifier {
            facts.append(Fact(name: "Team", value: teamIdentifier))
        }
        if let developer { facts.append(Fact(name: "Developer", value: developer)) }
        if let parent { facts.append(Fact(name: "Part of", value: parent)) }
        if let plistURL { facts.append(.path(isUnlistedFolder ? "Folder" : "Plist", plistURL.path)) }
        // launchd's own text, which can name another plist or the app that submitted the job:
        // shown, not sent.
        if let labelHeldBy { facts.append(Fact(name: "Label held by", value: labelHeldBy, inPrompt: false)) }
        return facts
    }
}

/// Everything the tab shows at one moment.
struct StartupSnapshot: Equatable, Sendable {
    var items: [StartupItem]
    var appleCount: Int
    var loginItemsError: String?
    /// The error is one that granting Full Disk Access would cure.
    var loginItemsNeedFullDiskAccess = false

    func items(in group: StartupItem.Group) -> [StartupItem] {
        items.filter { $0.group == group }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Joins the sources. `signature` is called for each executable path; the observer
    /// passes a cached reader, tests pass a table.
    static func build(
        launchd: LaunchdReader.Result, loginItems: [LoginItem], state: LaunchctlState,
        signature: (String) -> CodeSignature?
    ) -> StartupSnapshot {
        let byIdentifier = Dictionary(loginItems.map { ($0.identifier, $0) }, uniquingKeysWith: { a, _ in a })
        // macOS can hold more than one record for a plist: one whose label has since changed
        // stays beside the record made for the new label.
        var byPlistPath: [String: [LoginItem]] = [:]
        for item in loginItems {
            guard item.legacy, let url = item.url.flatMap(URL.init(string:)), url.isFileURL else { continue }
            byPlistPath[url.path, default: []].append(item)
        }

        var items: [StartupItem] = []
        var joined = Set<String>()
        let shared = launchd.sharedLabels

        for job in launchd.items {
            let (jobState, heldBy) = launchdState(job, state: state, shared: shared)
            let records = byPlistPath[job.plistURL.path] ?? []
            joined.formUnion(records.map(\.identifier))
            let registered = records.first { $0.jobLabel == job.label } ?? records.first
            let started = job.program.map {
                CodeSignature.started(program: $0, arguments: job.arguments, environmentPath: job.environmentPath,
                                      asRoot: job.scope == .daemon, account: job.account, root: job.root,
                                      reading: signature)
            }
            let runsNamedFile = started?.runsNamedFile ?? (job.root != .another)
            let place = place(of: job, in: jobState)
            let triggerParts = Trigger.parts(job.triggers, scope: job.scope, place: place)
            let schedule = Trigger.sentenceParts(job.triggers, scope: job.scope, place: place)
            items.append(StartupItem(
                id: job.plistURL.path,
                label: job.label,
                group: group(for: job.scope),
                name: registered?.name ?? job.label,
                program: job.program,
                arguments: job.arguments,
                trigger: job.isPlaceholder ? "never" : triggerParts.map(\.text).joined(),
                triggerParts: job.isPlaceholder ? [] : triggerParts,
                listedSchedule: schedule.set.map { StartupItem.ListedSchedule(set: $0, runs: schedule.runs) },
                state: jobState,
                signature: started?.signature,
                codeVersion: started?.version ?? .unknown,
                developer: runsNamedFile ? registered?.developerName : nil,
                teamIdentifier: runsNamedFile ? registered?.teamIdentifier : nil,
                parent: nil,
                plistURL: job.plistURL,
                isLoginItem: registered != nil,
                launchdScope: job.scope,
                launchDomain: job.domains.first { state[$0].services[job.label] != nil } ?? job.domains[0],
                labelHeldBy: heldBy,
                loadsForUser: job.loadsForUser))
        }

        for plist in launchd.unreadable {
            // With Full Disk Access macOS has a record of the plist, which knows what runs.
            let records = byPlistPath[plist.url.path] ?? []
            joined.formUnion(records.map(\.identifier))
            let registered = records.first
            let path = registered?.executablePath.flatMap { $0.hasPrefix("/") ? $0 : nil }
            let signed = registered.flatMap { item in path.flatMap { registeredSignature(of: item, at: $0, reading: signature) } }
            items.append(StartupItem(
                id: plist.url.path,
                label: registered?.jobLabel ?? plist.url.path,
                group: group(for: plist.scope),
                name: registered?.name ?? plist.url.deletingPathExtension().lastPathComponent,
                program: path,
                trigger: nil,
                state: plist.isFolder ? .unlisted(reason: plist.reason) : .unreadable(reason: plist.reason),
                signature: signed,
                codeVersion: path.map { .of(program: $0, signature: signed) } ?? .unknown,
                developer: registered?.developerName,
                teamIdentifier: registered?.teamIdentifier,
                plistURL: plist.url,
                isLoginItem: registered != nil,
                launchdScope: plist.isFolder ? nil : plist.scope))
        }

        var ids = Set(items.map(\.id))
        // An app record without the enabled bit is only the container for its helpers
        // and extensions; System Settings does not list it under Open at Login.
        let unlisted = loginItems.filter {
            ($0.isStartupItem || $0.isExtension) && !joined.contains($0.identifier) && ($0.kind != .app || $0.enabled)
        }
        let recordJobs = recordJobs(of: unlisted, byIdentifier: byIdentifier, launchd: launchd, state: state)
        for (index, item) in unlisted.enumerated() {
            let plist = plist(of: item)
            let plistIsGone = item.legacy && item.isLaunchItem && (plist.map(isGone) ?? false)
            if plistIsGone, !mayBeLoaded(item, elsewhere: recordJobs[index]?.elsewhere ?? [], state: state) { continue }
            let container = item.container.flatMap { byIdentifier[$0] }
            let path = executablePath(of: item, container: container)
            // An agent or daemon its app registered runs what the plist inside the app says.
            let bundle = bundle(of: container)
            let job = registeredJob(of: item, in: bundle)
            let program = job.flatMap { job in job.bundleProgram.flatMap { bundle?.appending(path: $0).path } ?? job.program } ?? path
            let started: (signature: CodeSignature?, version: LaunchedVersion, runsNamedFile: Bool)?
            if let job, let program {
                started = CodeSignature.started(program: program, arguments: job.arguments, environmentPath: job.environmentPath,
                                                asRoot: item.kind == .daemon, account: job.account, root: job.root,
                                                reading: signature)
            } else {
                started = path.map {
                    let signed = registeredSignature(of: item, at: $0, reading: signature)
                    return (signed, .of(program: $0, signature: signed), true)
                }
            }
            let runsNamedFile = started?.runsNamedFile ?? (job?.root != .another)
            let itemState = loginItemState(item, job: job, plistIsGone: plistIsGone, recordJobs: recordJobs[index]?.shown ?? [], state: state)
            // The id the row has once the plist is read and the record joins it. A second record
            // for the plist keeps its own.
            let plistPath = item.legacy ? plist?.path : nil
            let id = plistPath.flatMap { ids.contains($0) ? nil : $0 } ?? item.identifier
            ids.insert(id)
            items.append(StartupItem(
                id: id,
                label: item.jobLabel ?? item.identifier,
                group: item.isExtension ? .extensions : item.kind == .app ? .loginItems : .background,
                name: item.name,
                program: program,
                arguments: job?.arguments ?? [],
                trigger: trigger(for: item, place: job.flatMap { place(of: $0, in: itemState) }),
                state: itemState,
                signature: started?.signature,
                codeVersion: started?.version ?? .unknown,
                developer: runsNamedFile ? item.developerName ?? container?.developerName : nil,
                teamIdentifier: runsNamedFile ? item.teamIdentifier : nil,
                parent: container.map { $0.name } ?? item.container,
                plistURL: plist,
                isLoginItem: true,
                launchdScope: nil))
        }

        return StartupSnapshot(items: items, appleCount: launchd.appleCount)
    }

    private static func group(for scope: LaunchdItem.Scope) -> StartupItem.Group {
        switch scope {
        case .userAgent: .userAgents
        case .globalAgent: .globalAgents
        case .daemon: .daemons
        }
    }

    /// The job's state, and what holds its label when launchd's job of that label is another
    /// plist's.
    private static func launchdState(
        _ job: LaunchdItem, state: LaunchctlState, shared: [LaunchDomain: Set<String>]
    ) -> (StartupItem.State, heldBy: String?) {
        if job.isPlaceholder { return (.placeholder, nil) }
        var heldBy: String?
        // A loaded job runs whatever the plist says, and a disable only stops the next load.
        if let domain = job.domains.first(where: { state[$0].services[job.label] != nil }),
           let service = state[domain].services[job.label] {
            if let path = state[domain].jobPaths[job.label] {
                if !Launchctl.isSameFile(path, job.plistURL.path) { heldBy = path }
            } else if shared[domain]?.contains(job.label) == true {
                // Another plist carries the label: the job is this one's only if launchd says so.
                return (.unknown(reason: "Another plist carries its label, and launchd did not say which of them its loaded job came from"), nil)
            }
            if heldBy == nil {
                if let pid = service.pid { return (.running(pid: pid), nil) }
                return (.idle(lastExitStatus: service.lastExitStatus), nil)
            }
        }
        let domains = job.domains.map { state[$0] }
        if let reason = domains.lazy.compactMap(\.unread).first { return (.unknown(reason: reason), heldBy) }
        if domains.lazy.compactMap({ $0.overrides[job.label] }).first ?? job.disabled { return (.disabled, heldBy) }
        return (job.sessionLimit.map { .limited(to: $0) } ?? .notLoaded, heldBy)
    }

    /// Where a job limited to sessions Tattle cannot read loads, nil for any other. One launchd
    /// has loaded in the user's own session runs there, whatever its plist says.
    private static func place(of job: LaunchdItem, in state: StartupItem.State) -> String? {
        state.isLoaded ? nil : job.sessionLimit?.place
    }

    /// Whether nothing is at the plist's path. One Tattle is refused may be there.
    fileprivate static func isGone(_ plist: URL) -> Bool {
        var info = stat()
        return stat(plist.path, &info) != 0 && errno == ENOENT
    }

    /// Whether launchd has the job of a record's label, or could not be asked. macOS keeps its
    /// record of a plist for a time after the plist is deleted, and with no job either nothing
    /// is left to start. A job in one of the domains `elsewhere` has the row of another plist.
    private static func mayBeLoaded(_ item: LoginItem, elsewhere: Set<LaunchDomain>, state: LaunchctlState) -> Bool {
        let domains: [LaunchDomain] = item.kind == .daemon ? [.system] : [.gui, .user]
        return domains.contains { domain in
            state[domain].unread != nil || item.jobLabel.map { state[domain].services[$0] != nil && !elsewhere.contains(domain) } ?? true
        }
    }

    /// What launchd has of a record's label.
    private struct RecordJobs {
        /// The jobs the record's row shows.
        var shown: [LaunchctlState.Service] = []
        /// The domains whose job came from another plist, by launchd's word, that has a row.
        var elsewhere: Set<LaunchDomain> = []
    }

    /// The jobs launchd has that macOS's records of plists show, by the record's place in
    /// `items`, which are the login items that get rows of their own. One row at most shows a
    /// job, and a deleted plist's record comes last: a job that no other row shows is still
    /// running, and would otherwise be in none.
    private static func recordJobs(
        of items: [LoginItem], byIdentifier: [String: LoginItem], launchd: LaunchdReader.Result, state: LaunchctlState
    ) -> [Int: RecordJobs] {
        var jobs: [Int: RecordJobs] = [:]
        let records = items.indices.filter { items[$0].legacy && items[$0].isLaunchItem && items[$0].jobLabel != nil }
        let deleted = Set(records.filter { plist(of: items[$0]).map(isGone) ?? false })
        // What the rows of the items apps registered look their jobs up by.
        lazy var registered = items.filter { !$0.legacy }.map { item in
            lookup(of: item, job: registeredJob(of: item, in: bundle(of: item.container.flatMap { byIdentifier[$0] })))
        }
        for domain in [LaunchDomain.gui, .user, .system] {
            let here = records.filter { (items[$0].kind == .daemon) == (domain == .system) }
            for (label, sharing) in Dictionary(grouping: here, by: { items[$0].jobLabel ?? "" }) {
                guard let service = state[domain].services[label],
                      !registered.contains(where: { $0?.label == label && $0?.domains.contains(domain) == true }) else { continue }
                // What submitted a job that came from no plist is no path.
                let source = state[domain].jobPaths[label], path = source.flatMap { $0.hasPrefix("/") ? $0 : nil }
                let shows: Int?
                if let path {
                    let own = sharing.filter { plist(of: items[$0]).map { Launchctl.isSameFile(path, $0.path) } ?? false }
                    if !own.isEmpty || hasRow(path, among: items, launchd: launchd) {
                        shows = own.first
                        for other in sharing where !own.contains(other) { jobs[other, default: RecordJobs()].elsewhere.insert(domain) }
                    } else {
                        shows = sharing.first(where: deleted.contains)
                    }
                } else if launchd.labels[domain]?.contains(label) == true {
                    shows = nil
                } else {
                    shows = (source == nil ? sharing.first { !deleted.contains($0) } : nil) ?? sharing.first(where: deleted.contains)
                }
                if let shows { jobs[shows, default: RecordJobs()].shown.append(service) }
            }
        }
        return jobs
    }

    /// Whether the plist launchd names has a row of its own: a listed one, or one macOS has a
    /// record of that is there.
    private static func hasRow(_ path: String, among items: [LoginItem], launchd: LaunchdReader.Result) -> Bool {
        launchd.items.contains { Launchctl.isSameFile(path, $0.plistURL.path) }
            || launchd.unreadable.contains { !$0.isFolder && Launchctl.isSameFile(path, $0.url.path) }
            || items.contains { item in
                item.legacy && item.isLaunchItem && plist(of: item).map { !isGone($0) && Launchctl.isSameFile(path, $0.path) } ?? false
            }
    }

    /// The plist a record names by its own path.
    private static func plist(of item: LoginItem) -> URL? {
        item.url.flatMap(URL.init(string:)).flatMap { $0.isFileURL && $0.pathExtension == "plist" ? $0 : nil }
    }

    private static func bundle(of container: LoginItem?) -> URL? {
        container?.url.flatMap(URL.init(string:)).flatMap { $0.isFileURL ? $0 : nil }
    }

    /// The label and the domains an item an app registered has its job under; nil for an app,
    /// whose jobs' labels launchd makes. `job` is as in `loginItemState`.
    private static func lookup(of item: LoginItem, job: LaunchdItem?) -> (label: String, domains: [LaunchDomain])? {
        switch item.kind {
        case .app: nil
        case .agent, .daemon:
            (job?.label ?? item.registeredLabel).map { ($0, job?.domains ?? (item.kind == .daemon ? [.system] : [.gui, .user])) }
        default: item.bundleIdentifier.map { ($0, [.gui]) }
        }
    }

    /// `job` is the plist inside its app of an agent or daemon the app registered, when it
    /// was read: it says the label, and which of the user's domains an agent loads in. Without
    /// it an agent is looked for in both. `recordJobs` are the jobs a record of a plist shows.
    private static func loginItemState(
        _ item: LoginItem, job: LaunchdItem?, plistIsGone: Bool, recordJobs: [LaunchctlState.Service], state: LaunchctlState
    ) -> StartupItem.State {
        let pid: Int32?
        // The job launchd has of an agent or daemon.
        var loaded: LaunchctlState.Service?
        switch item.kind {
        case .app: pid = item.bundleIdentifier.flatMap { state.gui.appPID(bundleIdentifier: $0) }
        case .agent, .daemon:
            let services = item.legacy ? recordJobs : lookup(of: item, job: job).map { label, domains in domains.compactMap { state[$0].services[label] } } ?? []
            loaded = services.first { $0.pid != nil } ?? services.first
            pid = loaded?.pid
        default: pid = item.bundleIdentifier.flatMap { state.gui.services[$0]?.pid }
        }
        if let pid { return .running(pid: pid) }
        // The job is all that is left of an item whose plist was deleted: no switch speaks for it.
        if plistIsGone, let loaded { return .idle(lastExitStatus: loaded.lastExitStatus) }
        switch item.kind {
        // A helper, or an agent its app registered, runs only with both bits set: the app sets
        // enabled when it turns the item on, and allowed stays set after the app turns it off.
        case .loginItemHelper,
             .agent where !item.legacy:
            if !item.enabled { return .notTurnedOn }
            if !item.allowed { return .off }
            // An agent launchd has loaded and is not running reads as any such job does.
            if let loaded { return .idle(lastExitStatus: loaded.lastExitStatus) }
            return job?.sessionLimit.map { .limited(to: $0) } ?? .enabled
        // No record has shown what the enabled bit does for the other kinds: they keep to the
        // allowed bit.
        default:
            return item.allowed ? .enabled : .off
        }
    }

    /// `place` is where an agent loads that is limited to sessions other than the user's own.
    private static func trigger(for item: LoginItem, place: String?) -> String? {
        switch item.kind {
        case .app, .loginItemHelper: "at login"
        // No app registered a plist macOS only has a record of.
        case .agent: item.legacy ? "at login" : (place ?? "at login") + ", by its app"
        case .daemon: item.legacy ? "at boot" : "at boot, by its app"
        case .backgroundRefresh: "in the background"
        case .spotlightImporter: "when Spotlight indexes its files"
        case .dockTilePlugin: "while its app is in the Dock"
        case .appExtension: "when macOS needs it"
        case .other: nil
        }
    }

    /// The job in the plist inside its app of an agent or daemon the app registered, which
    /// macOS's record names by its path in the app, `bundle`. Nil for any other item, and when
    /// the plist cannot be read or is empty.
    private static func registeredJob(of item: LoginItem, in bundle: URL?) -> LaunchdItem? {
        guard item.isLaunchItem, !item.legacy, let bundle, let relative = item.url, URL(string: relative)?.scheme == nil else { return nil }
        let plist = bundle.appending(path: relative.removingPercentEncoding ?? relative)
        guard plist.pathExtension == "plist", let data = try? Data(contentsOf: plist),
              let job = try? LaunchdItem.parse(data, url: plist, scope: item.kind == .daemon ? .daemon : .userAgent),
              !job.isPlaceholder else { return nil }
        return job
    }

    /// How a registered item reads by its executable alone, when no plist says what else its
    /// line holds: one among Apple's developer tools as unnamed code, and a launch agent or
    /// daemon as a launch item with no arguments does.
    private static func registeredSignature(
        of item: LoginItem, at path: String, reading signature: (String) -> CodeSignature?
    ) -> CodeSignature? {
        let signed = signature(path)
        let realPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if LaunchedCode.Identity(path: path, signature: signed, realPath: realPath).isDeveloperTool { return CodeSignature(signer: .unnamed) }
        return item.isLaunchItem ? CodeSignature.launchItem(running: path, signature: signed) : signed?.located(at: realPath)
    }

    /// The app bundle for an app, or the helper's path inside its container.
    private static func executablePath(of item: LoginItem, container: LoginItem?) -> String? {
        if let path = item.executablePath, path.hasPrefix("/") { return path }
        guard let url = item.url else { return nil }
        if let absolute = URL(string: url), absolute.isFileURL { return absolute.path }
        if let base = container?.url.flatMap(URL.init(string:)), base.isFileURL {
            return base.appending(path: item.executablePath ?? url).path
        }
        return nil
    }
}

extension LaunchdReader.Result {
    /// The labels the listed plists carry, by the domains their jobs load in: launchd's job of
    /// one can come from a plist that is not listed, so where it came from must be asked.
    var labels: [LaunchDomain: Set<String>] { labelCounts.mapValues { Set($0.keys) } }

    /// `labels`, with those of the deleted plists macOS still has a record of: a job of such a
    /// label can have come from another plist since.
    func labels(with records: [LoginItem]) -> [LaunchDomain: Set<String>] {
        var labels = labels
        for record in records where record.legacy && record.isLaunchItem {
            guard let label = record.jobLabel, let plist = record.url.flatMap(URL.init(string:)), plist.isFileURL,
                  StartupSnapshot.isGone(plist) else { continue }
            for domain in record.kind == .daemon ? [LaunchDomain.system] : [.gui, .user] { labels[domain, default: []].insert(label) }
        }
        return labels
    }

    /// Labels more than one plist carries within a domain. launchd holds one job per label in a
    /// domain, so whose a loaded job of such a label is depends on launchd's answer alone.
    var sharedLabels: [LaunchDomain: Set<String>] {
        labelCounts.mapValues { Set($0.filter { $0.value > 1 }.keys) }.filter { !$0.value.isEmpty }
    }

    /// How many plists carry each label within a domain. An empty plist is no job: its label is
    /// only its file's name.
    private var labelCounts: [LaunchDomain: [String: Int]] {
        var counts: [LaunchDomain: [String: Int]] = [:]
        for job in items where !job.isPlaceholder {
            for domain in job.domains { counts[domain, default: [:]][job.label, default: 0] += 1 }
        }
        return counts
    }
}
