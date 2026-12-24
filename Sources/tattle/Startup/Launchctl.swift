import Foundation
import os

/// What launchd currently says about its jobs, read through `launchctl print` for the
/// user's two domains and the system one. All work without privileges. A label names a job
/// within one domain, so they are kept apart.
struct LaunchctlState: Equatable, Sendable {
    struct Service: Equatable, Sendable {
        var pid: Int32?
        /// Exit status of the last run, nil if it never ran.
        var lastExitStatus: Int32?
    }

    struct Domain: Equatable, Sendable {
        /// Label to state, for every job loaded in the domain.
        var services: [String: Service] = [:]
        /// Labels with a launchd override, and whether it is disabled.
        var overrides: [String: Bool] = [:]
        /// Why the domain could not be read, nil when it was: its jobs' state is then not known.
        var unread: String? = nil
        /// Label to the plist launchd says its loaded job came from, or what submitted a job
        /// that has none. Read only for the labels asked for: those of the listed plists, and
        /// of the deleted ones macOS still has a record of.
        var jobPaths: [String: String] = [:]

        /// The process of an app, whose job launchd labels
        /// `application.<bundle id>.<number>.<number>`, with a UUID after the numbers for some
        /// (seen on macOS 26), one for each copy that is open: the lowest pid of them, so that
        /// every reading gives the same one.
        func appPID(bundleIdentifier: String) -> Int32? {
            let prefix = "application.\(bundleIdentifier)."
            return services.compactMap { label, service -> Int32? in
                guard label.hasPrefix(prefix) else { return nil }
                // Another app's bundle id can start with this one's: only two numbers, or two
                // numbers and a UUID, may follow.
                let rest = label.dropFirst(prefix.count).split(separator: ".", omittingEmptySubsequences: false)
                guard (2...3).contains(rest.count), rest.prefix(2).allSatisfy({ UInt64($0) != nil }),
                      rest.dropFirst(2).allSatisfy({ UUID(uuidString: String($0)) != nil }) else { return nil }
                return service.pid
            }.min()
        }
    }

    /// `gui/<uid>`: agents of the logged-in session.
    var gui = Domain()
    /// `user/<uid>`: agents limited to the Background session.
    var user = Domain()
    var system = Domain()

    /// `pathsOf` names, per domain, the labels whose loaded job's plist is asked for, one run
    /// each. A run takes most of a tenth of a second, nearly all of it waiting, so a domain's
    /// are made side by side.
    static func read(pathsOf labels: [LaunchDomain: Set<String>] = [:]) -> LaunchctlState {
        // One run per domain: `print` ends with the overrides `print-disabled` lists.
        func read(_ domain: LaunchDomain) -> Domain {
            var read = Self.domain(domain.name, printed: try? Launchctl.run(["print", domain.name]))
            let loaded = Array(labels[domain] ?? []).filter { read.services[$0] != nil }
            let paths = OSAllocatedUnfairLock(initialState: [String: String]())
            DispatchQueue.concurrentPerform(iterations: loaded.count) { index in
                let label = loaded[index]
                let path = Launchctl.loadedPath(of: label, in: domain)
                paths.withLock { $0[label] = path }
            }
            read.jobPaths = paths.withLock { $0 }
            return read
        }
        return LaunchctlState(gui: read(.gui), user: read(.user), system: read(.system))
    }

    /// A domain from what `launchctl print <name>` gave; `result` is nil when it could not start.
    /// A run that fails, or prints no list of jobs, leaves the domain unread rather than empty.
    static func domain(_ name: String, printed result: (status: Int32, stdout: String, stderr: String)?) -> Domain {
        guard let result else { return Domain(unread: "launchctl could not be started") }
        guard result.status == 0 else {
            let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return Domain(unread: "launchctl print \(name) failed with status \(result.status)" + (message.isEmpty ? "" : ": \(message)"))
        }
        guard let services = parseServices(result.stdout) else { return Domain(unread: "launchctl print \(name) listed no jobs") }
        return Domain(services: services, overrides: parseOverrides(result.stdout))
    }

    subscript(_ domain: LaunchDomain) -> Domain {
        switch domain {
        case .gui: gui
        case .user: user
        case .system: system
        }
    }

    /// The `services = { pid status label }` block of `launchctl print <domain>`, nil when the
    /// output has none (`disabled services` is another block). The label is everything after
    /// the tab that follows the status, spaces and tabs included.
    static func parseServices(_ output: String) -> [String: Service]? {
        var services: [String: Service]?
        for line in output.split(separator: "\n") {
            if services == nil {
                if line.trimmingCharacters(in: .whitespaces) == "services = {" { services = [:] }
                continue
            }
            if line.trimmingCharacters(in: .whitespaces) == "}" { break }
            let fields = line.split(maxSplits: 2, whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count == 3 else { continue }
            let status = fields[1]
            let rest = line[status.endIndex...].drop { $0 == " " }
            guard rest.first == "\t", rest.count > 1 else { continue }
            let pid = Int32(fields[0]).flatMap { $0 > 0 ? $0 : nil }
            services?[String(rest.dropFirst())] = Service(pid: pid, lastExitStatus: Int32(status))
        }
        return services
    }

    /// The `"label" => disabled|enabled` lines of `launchctl print <domain>`'s
    /// `disabled services` block, which are all `launchctl print-disabled <domain>` prints.
    static func parseOverrides(_ output: String) -> [String: Bool] {
        var overrides: [String: Bool] = [:]
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("\""), let close = trimmed.dropFirst().firstIndex(of: "\"") else { continue }
            let label = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            if trimmed.hasSuffix("=> disabled") { overrides[label] = true }
            else if trimmed.hasSuffix("=> enabled") { overrides[label] = false }
        }
        return overrides
    }
}

/// Where launchd keeps a job.
enum LaunchDomain: Hashable, Sendable {
    case gui, user, system

    var name: String {
        switch self {
        case .gui: "gui/\(getuid())"
        case .user: "user/\(getuid())"
        case .system: "system"
        }
    }
}

/// Loading and unloading jobs in the user's domains. Daemons live in the system domain,
/// which needs root, so they are not offered.
enum Launchctl {
    enum ControlError: Error, Equatable {
        case failed(status: Int32, message: String)
    }

    static func load(plist: URL, in domain: LaunchDomain = .gui) throws {
        try check(run(["bootstrap", domain.name, plist.path]))
    }

    /// Unloads the label's job only when launchd says it came from `plist`: another plist can
    /// carry the label, or a job be loaded under it from elsewhere, and that job is not this
    /// plist's to unload.
    static func unload(label: String, in domain: LaunchDomain = .gui, from plist: URL) throws {
        let target = domain.name + "/" + label
        let printed = try run(["print", target])
        // A job gone since the list was read fails here, in launchctl's own words.
        try check(printed)
        let path = jobPath(printed.stdout)
        guard let path, isSameFile(path, plist.path) else {
            throw ControlError.failed(status: 0, message: "launchd's job for this label was not loaded from this plist"
                                      + (path.map { " but from \($0)" } ?? "") + "; nothing was unloaded")
        }
        try check(run(["bootout", target]))
    }

    /// The plist launchd says the label's loaded job came from, nil when it cannot say.
    static func loadedPath(of label: String, in domain: LaunchDomain) -> String? {
        guard let result = try? run(["print", domain.name + "/" + label]), result.status == 0 else { return nil }
        return jobPath(result.stdout)
    }

    /// The job's `path = ` line in `launchctl print <domain>/<label>`: a plist's path, or what
    /// submitted a job that has none. The output is not trusted: a label can hold a line
    /// break, so the line is taken only when it is the job's one line at the first level.
    static func jobPath(_ output: String) -> String? {
        let paths = output.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.hasPrefix("\tpath = ") }
            .map { String($0.dropFirst("\tpath = ".count)) }
        guard paths.count == 1, let path = paths.first, !path.isEmpty else { return nil }
        return path
    }

    /// Whether launchd's path names the plist at `path`. launchd reports the real path it
    /// loaded, with links resolved at the load (seen on macOS 26 for a link in LaunchAgents, a
    /// link elsewhere, `/tmp` and a relative path), so its path is compared as it is and never
    /// resolved: a file there could since have become a link to this plist. Only `path` is
    /// resolved, now; of a file gone, what is left of its path is.
    static func isSameFile(_ reported: String, _ path: String) -> Bool {
        guard reported.hasPrefix("/") else { return false }
        return reported == realPath(path)
    }

    /// `path` with its links resolved as far as it leads to something: the rest, a deleted file
    /// and the folders deleted with it, keeps its names.
    private static func realPath(_ path: String) -> String {
        var found = path, gone: [String] = []
        while true {
            if let resolved = realpath(found, nil) {
                defer { free(resolved) }
                return gone.reversed().reduce(URL(fileURLWithPath: String(cString: resolved))) { $0.appending(path: $1) }.path
            }
            let url = URL(fileURLWithPath: found).standardizedFileURL
            guard url.path != "/" else { return path }
            gone.append(url.lastPathComponent)
            found = url.deletingLastPathComponent().path
        }
    }

    static func canControl(_ scope: LaunchdItem.Scope) -> Bool {
        scope != .daemon
    }

    private static func check(_ result: (status: Int32, stdout: String, stderr: String)) throws {
        guard result.status == 0 else {
            let message = (result.stderr.isEmpty ? result.stdout : result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ControlError.failed(status: result.status, message: message)
        }
    }

    /// A run ended at the limit reads as one that failed, with the signal that ended it as its
    /// status and the reason in place of what launchctl would say.
    static func run(_ arguments: [String], limit: TimeInterval = SystemCommand.limit) throws -> (status: Int32, stdout: String, stderr: String) {
        do {
            let result = try SystemCommand.run("/bin/launchctl", arguments, limit: limit)
            return (result.status, String(decoding: result.stdout, as: UTF8.self), String(decoding: result.stderr, as: UTF8.self))
        } catch is SystemCommand.TimedOut {
            return (SIGKILL, "", "launchctl did not finish within \(Int(limit)) seconds")
        }
    }
}
