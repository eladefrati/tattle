import Foundation

/// One launchd job read from a property list in an agents or daemons folder.
struct LaunchdItem: Equatable, Sendable {
    enum Scope: String, CaseIterable, Sendable {
        /// ~/Library/LaunchAgents: runs as this user, at login.
        case userAgent
        /// /Library/LaunchAgents: runs as whoever logs in.
        case globalAgent
        /// /Library/LaunchDaemons: runs as root at boot.
        case daemon

        var folder: URL {
            switch self {
            case .userAgent: FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/LaunchAgents")
            case .globalAgent: URL(fileURLWithPath: "/Library/LaunchAgents")
            case .daemon: URL(fileURLWithPath: "/Library/LaunchDaemons")
            }
        }

        var title: String {
            switch self {
            case .userAgent: "Your agents"
            case .globalAgent: "Agents for all users"
            case .daemon: "Daemons"
            }
        }
    }

    var label: String
    var scope: Scope
    var plistURL: URL
    /// The executable: `Program`, or the first of `ProgramArguments`.
    var program: String?
    /// The executable by its path inside the app that registered the job (`BundleProgram`),
    /// which launchd runs for such a job.
    var bundleProgram: String? = nil
    /// Arguments after argv[0], the first of `ProgramArguments`.
    var arguments: [String]
    /// The PATH the plist sets for the job (`EnvironmentVariables`); nil when the job runs
    /// with launchd's own.
    var environmentPath: String? = nil
    /// The folder launchd changes the root to before it starts the job (`RootDirectory`).
    var rootDirectory: String? = nil
    /// Which root folder a job runs under.
    enum Root: Equatable, Sendable {
        /// This Mac's, as with no `RootDirectory` ("/", "//", "/.").
        case own
        /// This Mac's, by a path that leads back to it: a link, or ".." ("/usr/..").
        case ownByAnotherPath
        /// Another folder, so that the file at a path in the plist is not the file that runs.
        /// One that is not there, or that this user cannot follow, counts as another.
        case another

        /// The root folder `path` leads to now; with none, this Mac's.
        init(at path: String?) {
            self = .own
            guard let path else { return }
            guard path.hasPrefix("/") else { self = .another; return }
            if path.split(separator: "/").allSatisfy({ $0 == "." }) { return }
            guard let resolved = realpath(path, nil) else { self = .another; return }
            defer { free(resolved) }
            self = String(cString: resolved) == "/" ? .ownByAnotherPath : .another
        }
    }
    var root: Root { Root(at: rootDirectory) }
    /// The account the plist has a daemon run as (`UserName`), nil for root.
    var account: LaunchedCode.Account? = nil
    var triggers: [Trigger]
    /// `LimitLoadToSessionType`: the sessions this agent loads in; empty for the default.
    var sessionTypes: [String] = []
    /// `Disabled` in the plist. launchd's own override state comes from launchctl.
    var disabled: Bool
    var associatedBundleIdentifiers: [String]
    /// An empty plist: launchd ignores it, nothing runs. Updaters leave these behind, or
    /// write them to block themselves.
    var isPlaceholder: Bool = false

    /// Where launchd loads this job: a daemon in the system domain, an agent in the GUI
    /// session unless its plist limits it. `Aqua` agents load in `gui/<uid>` and `Background`
    /// ones in `user/<uid>`, as Apple's do; one with both is looked for in both, and so is one
    /// that belongs to neither (`loadsForUser`).
    var domains: [LaunchDomain] {
        if scope == .daemon { return [.system] }
        let domains = sessionDomains
        return domains.isEmpty ? [.gui, .user] : domains
    }

    /// Whether an agent loads in the user's domains at all: one limited to other sessions, the
    /// login window's (`LoginWindow`), does not.
    var loadsForUser: Bool { scope != .daemon && !sessionDomains.isEmpty }

    /// Sessions other than the user's own that an agent can be limited to: it loads in none of
    /// the domains Tattle reads.
    enum SessionLimit: Equatable, Sendable {
        case loginWindow, ssh, loginWindowAndSSH

        /// What the row says in place of the job's state.
        var text: String {
            switch self {
            case .loginWindow: "login window only"
            case .ssh: "ssh sessions only"
            case .loginWindowAndSSH: "login window and ssh only"
            }
        }

        /// Where the job loads.
        var place: String {
            switch self {
            case .loginWindow: "at the login window"
            case .ssh: "in ssh sessions"
            case .loginWindowAndSSH: "at the login window and in ssh sessions"
            }
        }
    }

    /// What an agent is limited to, nil when it can load in one of the user's domains, or when
    /// its session types are others.
    var sessionLimit: SessionLimit? {
        guard scope != .daemon else { return nil }
        return switch Set(sessionTypes) {
        case ["LoginWindow"]: .loginWindow
        case ["StandardIO"]: .ssh
        case ["LoginWindow", "StandardIO"]: .loginWindowAndSSH
        default: nil
        }
    }

    /// The user's domains the session types name.
    private var sessionDomains: [LaunchDomain] {
        if sessionTypes.isEmpty { return [.gui] }
        return (sessionTypes.contains("Aqua") ? [.gui] : []) + (sessionTypes.contains("Background") ? [.user] : [])
    }

    enum ParseError: Error, Equatable {
        case notADictionary
        case noLabel
    }

    /// Reads one plist. Unknown keys are ignored; a plist without a label is rejected
    /// because launchd rejects it too.
    static func parse(_ data: Data, url: URL, scope: Scope) throws -> LaunchdItem {
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { throw ParseError.notADictionary }
        if plist.isEmpty {
            return LaunchdItem(
                label: url.deletingPathExtension().lastPathComponent, scope: scope, plistURL: url,
                program: nil, arguments: [], triggers: [], disabled: false,
                associatedBundleIdentifiers: [], isPlaceholder: true)
        }
        guard let label = plist["Label"] as? String, !label.isEmpty else { throw ParseError.noLabel }

        let programArguments = plist["ProgramArguments"] as? [String] ?? []
        let program = plist["Program"] as? String ?? programArguments.first
        // ProgramArguments[0] is argv[0] even when Program names the executable.
        let arguments = Array(programArguments.dropFirst())

        return LaunchdItem(
            label: label, scope: scope, plistURL: url, program: program, bundleProgram: plist["BundleProgram"] as? String,
            arguments: arguments,
            environmentPath: (plist["EnvironmentVariables"] as? [String: Any])?["PATH"] as? String,
            rootDirectory: plist["RootDirectory"] as? String,
            account: (plist["UserName"] as? String).map {
                LaunchedCode.Account(name: $0, setsGroups: plist["GroupName"] != nil || plist["InitGroups"] as? Bool == false)
            },
            triggers: Trigger.triggers(in: plist),
            sessionTypes: plist["LimitLoadToSessionType"] as? [String] ?? (plist["LimitLoadToSessionType"] as? String).map { [$0] } ?? [],
            disabled: plist["Disabled"] as? Bool ?? false,
            associatedBundleIdentifiers: plist["AssociatedBundleIdentifiers"] as? [String]
                ?? (plist["AssociatedBundleIdentifiers"] as? String).map { [$0] } ?? [])
    }
}

/// When launchd starts a job. A job can have several.
enum Trigger: Equatable, Sendable {
    /// `RunAtLoad`: when the job is loaded, which for agents is login and for daemons boot.
    case atLoad
    /// `KeepAlive`: restarted whenever it exits.
    case keepAlive
    /// `StartInterval`.
    case interval(seconds: Int)
    /// `StartCalendarInterval`.
    case calendar([CalendarEntry])
    /// `WatchPaths` and `QueueDirectories`.
    case watchPaths([String])
    /// `MachServices`, `Sockets` or `LaunchEvents`: started when something asks for it.
    case onDemand

    struct CalendarEntry: Equatable, Sendable {
        var minute: Int?
        var hour: Int?
        var day: Int?
        var weekday: Int?
        var month: Int?
    }

    static func triggers(in plist: [String: Any]) -> [Trigger] {
        var triggers: [Trigger] = []
        if plist["RunAtLoad"] as? Bool == true { triggers.append(.atLoad) }
        if let keepAlive = plist["KeepAlive"], keepAlive as? Bool != false, !(keepAlive as? [String: Any] ?? [:]).isEmpty || keepAlive as? Bool == true {
            triggers.append(.keepAlive)
        }
        if let seconds = plist["StartInterval"] as? Int, seconds > 0 { triggers.append(.interval(seconds: seconds)) }
        let calendars = (plist["StartCalendarInterval"] as? [[String: Any]])
            ?? (plist["StartCalendarInterval"] as? [String: Any]).map { [$0] } ?? []
        if !calendars.isEmpty {
            triggers.append(.calendar(calendars.map { entry in
                CalendarEntry(
                    minute: entry["Minute"] as? Int, hour: entry["Hour"] as? Int, day: entry["Day"] as? Int,
                    weekday: entry["Weekday"] as? Int, month: entry["Month"] as? Int)
            }))
        }
        let paths = (plist["WatchPaths"] as? [String] ?? []) + (plist["QueueDirectories"] as? [String] ?? [])
        if !paths.isEmpty { triggers.append(.watchPaths(paths)) }
        if plist["MachServices"] != nil || plist["Sockets"] != nil || plist["LaunchEvents"] != nil {
            triggers.append(.onDemand)
        }
        if triggers.isEmpty { triggers.append(.onDemand) }
        return triggers
    }

    /// Plain words for the row: "at login", "every hour", "daily at 10:30".
    func description(scope: LaunchdItem.Scope) -> String {
        switch self {
        case .atLoad: scope == .daemon ? "at boot" : "at login"
        case .keepAlive: "kept running"
        case .interval(let seconds): "every " + Self.duration(seconds)
        case .calendar(let entries): entries.map(Self.describe).joined(separator: "; ")
        case .watchPaths: parts(scope: scope).map(\.text).joined()
        case .onDemand: "on demand"
        }
    }

    /// The same words in parts, with each watched path held whole.
    func parts(scope: LaunchdItem.Scope) -> [Fact.Part] {
        guard case .watchPaths(let paths) = self else { return [.text(description(scope: scope))] }
        return [.text("when ")] + paths.map { [Fact.Part.path($0)] }.joined(separator: [.text(", ")]) + [.text(paths.count == 1 ? " changes" : " change")]
    }

    static func duration(_ seconds: Int) -> String {
        switch seconds {
        case ..<60: "\(seconds) s"
        case 60: "minute"
        case ..<3600 where seconds % 60 == 0: "\(seconds / 60) min"
        case ..<3600: "\(seconds) s"
        case 3600: "hour"
        case ..<86_400 where seconds % 3600 == 0: "\(seconds / 3600) h"
        case ..<86_400: "\(seconds / 60) min"
        case 86_400: "day"
        default: seconds % 86_400 == 0 ? "\(seconds / 86_400) days" : "\(seconds / 3600) h"
        }
    }

    private static let weekdays = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

    private static func name(ofMonth month: Int) -> String { Calendar.current.monthSymbols[max(0, min(month - 1, 11))] }

    static func describe(_ entry: CalendarEntry) -> String {
        if let set = listed(entry) { return "set for " + set }
        let time: String
        if let hour = entry.hour {
            time = String(format: "at %02d:%02d", hour, entry.minute ?? 0)
        } else if let minute = entry.minute {
            time = String(format: "every hour at :%02d", minute)
        } else {
            time = "every minute"
        }
        if let month = entry.month, let day = entry.day {
            return "yearly on \(name(ofMonth: month)) \(day) \(time)"
        }
        if let day = entry.day {
            return "monthly on day \(day) \(time)"
        }
        if let weekday = entry.weekday {
            return "every \(weekdays[max(0, min(weekday, 7))]) \(time)"
        }
        return entry.hour != nil ? "daily \(time)" : time
    }

    /// The parts an entry sets, for one with a month and no day, or with a weekday beside a day
    /// or a month; nil for any other. They are listed and no start is claimed, since launchd
    /// (seen on macOS 26) does not do what launchd.plist(5) says of them: a weekday and a day
    /// are to start the job on either, and it went by the weekday alone; a month is to limit
    /// the days, and it was ignored beside a weekday and did not start the job on a day of
    /// that month without one.
    private static func listed(_ entry: CalendarEntry) -> String? {
        guard entry.weekday == nil ? entry.month != nil && entry.day == nil : entry.day != nil || entry.month != nil else { return nil }
        let time: String? = switch (entry.hour, entry.minute) {
        case (let hour?, let minute?): String(format: "%02d:%02d", hour, minute)
        case (let hour?, nil): "hour \(hour)"
        case (nil, let minute?): "minute \(minute)"
        case (nil, nil): nil
        }
        return [entry.month.map(name(ofMonth:)), entry.day.map { "day \($0)" }, entry.weekday.map { weekdays[max(0, min($0, 7))] + "s" }, time]
            .compactMap { $0 }.joined(separator: ", ")
    }

    /// The words of `triggers`, in parts. `place` is where a job loads that is limited to
    /// sessions other than the user's own: it comes first, and stands for "at login".
    static func parts(_ triggers: [Trigger], scope: LaunchdItem.Scope, place: String?) -> [Fact.Part] {
        let said = triggers.filter { place == nil || $0 != .atLoad }.map { $0.parts(scope: scope) }
        return Array(((place.map { [[.text($0)]] } ?? []) + said).joined(separator: [.text(", ")]))
    }

    /// `triggers` apart, for a sentence: what they say of when the job runs, `place` as in
    /// `parts`, nil when they say nothing, and the entries that are only listed, nil when there
    /// are none.
    static func sentenceParts(_ triggers: [Trigger], scope: LaunchdItem.Scope, place: String?) -> (runs: String?, set: String?) {
        var runs = place.map { [$0] } ?? [], set: [String] = []
        for trigger in triggers where place == nil || trigger != .atLoad {
            guard case .calendar(let entries) = trigger else {
                runs.append(trigger.description(scope: scope))
                continue
            }
            let said = entries.filter { listed($0) == nil }
            if !said.isEmpty { runs.append(Trigger.calendar(said).description(scope: scope)) }
            set += entries.compactMap(listed)
        }
        return (runs.isEmpty ? nil : runs.joined(separator: ", "), set.isEmpty ? nil : set.joined(separator: "; "))
    }
}
