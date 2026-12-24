import Darwin
import Foundation
import os

/// One running process as the kernel lists it, with the usage numbers the current user
/// is allowed to read.
struct ProcessEntry: Equatable, Sendable, Identifiable {
    var pid: Int32
    var parentPid: Int32
    /// Effective user id, which is what `ps` shows as UID.
    var uid: UInt32
    /// What the process is: the script's name when an interpreter runs a script, else
    /// the executable's file name, else the name it was started under, else the kernel's
    /// command name, which is cut at 16 characters.
    var name: String
    var path: String?
    /// The program alone, when `name` is a title the process set for itself
    /// ("postgres: user db host(54321) idle"), which can hold a login, a database or a host.
    /// The panel shows the title; a prompt and the key an answer is kept under carry this.
    var program: String?
    /// Whose code the process runs: its executable's, or code an interpreter runs, so a row
    /// can name the interpreter and sign the code apart from it, with the interpreter's
    /// signature as a fact of its own.
    var runs = Runs.itsOwnCode
    /// The script an interpreter runs, as the command line gives it.
    var script: String?
    /// Command-line arguments, readable for the user's own processes only.
    var arguments: [String]?
    /// The path the kernel was given to start the program from, as it was given: through a
    /// link, or relative to a folder. Readable for the user's own processes only.
    var startedFrom: String?
    /// Whether the standard input is a terminal, where a person may be typing, or was one
    /// the process has set aside (`ProcessTable.standardInputIsTerminal`); nil when it cannot
    /// be read, as for another user's process.
    var standardInputIsTerminal: Bool?
    /// Working directory, readable for the user's own processes only.
    var workingDirectory: String?
    var started: Date
    var usage: ProcessUsage?
    /// The executable's signature as it was read to name the process, so that what the process
    /// is called and who signed it come from one reading. Nil for an entry listed without it,
    /// and when the file at its path is not the code it runs.
    var fileSignature: CodeSignature?
    /// That reading found the file at its path not to be the code it runs
    /// (`SignatureCache.ProcessReading`).
    var differsFromFile = false

    var id: Int32 { pid }

    /// The code a process runs. An interpreter is given by its file name.
    enum Runs: Equatable, Sendable {
        /// Its executable's.
        case itsOwnCode
        /// A script: a file (`script`), or the interpreter's standard input under launchd.
        case script(interpreter: String)
        /// Code the command line does not name as a file, not a script: inline code, what one
        /// of Apple's developer tools is told to run, or code its unreadable arguments would
        /// name. The row says "node, unnamed code" and signs it as such.
        case unnamedCode(interpreter: String)

        var interpreter: String? {
            switch self {
            case .itsOwnCode: nil
            case .script(let interpreter), .unnamedCode(let interpreter): interpreter
            }
        }
    }

    /// The interpreter's file name when the process runs code that is not its executable's.
    var interpreter: String? { runs.interpreter }

    /// The name and interpreter for an executable and its arguments, by what the process
    /// runs (`LaunchedCode.running`, which knows Apple's programs by `signature`). An
    /// interpreter running a script file is named after the file, or after the npm package
    /// the file belongs to; running other code or a folder, it is still marked as the
    /// interpreter, and so is one reading its standard input when that is a file or a pipe,
    /// not a person at a terminal: any that launchd started, and one whose standard input is
    /// known to be no terminal, now or set aside (`standardInputIsTerminal`). Otherwise the name the process was
    /// started under wins over the executable's file name, unless it is a home folder ("~" or
    /// "~user") or a relative path ending in "." or "..": a multi-call binary at a
    /// version-numbered path is "claude" or "ugrep", a login shell "-zsh" is zsh, and a node
    /// process that set its title keeps it.
    static func name(
        path: String?, arguments: [String]?, command: String, signature: CodeSignature? = nil, startedByLaunchd: Bool = false,
        standardInputIsTerminal: Bool? = nil, startedFrom: String? = nil
    ) -> (name: String, runs: Runs, script: String?, program: String?) {
        let executable = path.map { ($0 as NSString).lastPathComponent }
        var runs = Runs.itsOwnCode
        if let path {
            let identity = LaunchedCode.Identity(path: path, signature: signature)
            switch LaunchedCode.running(executable: path, arguments: arguments.map { Array($0.dropFirst()) }, identity: identity,
                                        startedAs: arguments?.first, startedFrom: startedFrom) {
            case .script(let script, let name): return (scriptName(script), .script(interpreter: name), script, nil)
            case .inline(let name, _), .unnamed(let name): runs = .unnamedCode(interpreter: name)
            case .standardInput(let name) where startedByLaunchd: runs = .script(interpreter: name)
            case .standardInput(let name) where identity.isDeveloperTool: runs = .unnamedCode(interpreter: name)
            case .standardInput(let name) where standardInputIsTerminal == false: runs = .script(interpreter: name)
            case .program, .standardInput, .undetermined, .noNamedFile: break
            }
        }
        if let first = arguments?.first {
            // A title with spaces ("npm exec @scope/pkg") is not a path, unless it starts
            // like one ("/Users/user/Library/Application Support/x/server").
            let isTitle = first.contains(" ") && !first.hasPrefix("/")
            let started = (isTitle ? Substring(first) : Substring((first as NSString).lastPathComponent)).drop { $0 == "-" }
            let isHomeFolder = first.hasPrefix("~") && first.drop { $0 != "/" }.allSatisfy { $0 == "/" }
            let isRelativeFolder = !first.hasPrefix("/") && (started == "." || started == "..")
            let namesFolder = !isTitle && (isHomeFolder || isRelativeFolder)
            if !started.isEmpty, !namesFolder {
                let program = isTitle ? Self.program(inTitle: started, file: executable ?? command) : nil
                return (String(started), runs, nil, program)
            }
        }
        return (executable ?? command, runs, nil, nil)
    }

    /// The program in a title: the file's name when the title starts with it, as a program
    /// whose name holds spaces does ("Acme Helper --type=gpu"), else the title's first word
    /// without its colon ("npm exec pkg" is npm, though node runs it), else the file's name.
    /// Nil when that is the whole title.
    private static func program(inTitle title: Substring, file: String) -> String? {
        var program = file
        if !title.hasPrefix(file + " "), !title.hasPrefix(file + ":"), title != file {
            var word = title.prefix { $0 != " " }
            while word.hasSuffix(":") { word.removeLast() }
            if !word.isEmpty { program = String(word) }
        }
        return program == title ? nil : program
    }

    /// This entry named by its executable's signature, for one listed without it: a renamed
    /// copy of Apple's interpreter or one of Apple's developer tools is known only by that.
    func named(signature: CodeSignature?) -> ProcessEntry {
        guard let path else { return self }
        let named = Self.name(path: path, arguments: arguments, command: name, signature: signature, startedByLaunchd: parentPid == 1,
                              standardInputIsTerminal: standardInputIsTerminal, startedFrom: startedFrom)
        var entry = self
        (entry.name, entry.runs, entry.script, entry.program) = named
        return entry
    }

    /// The executable's signature as `reading` gives it for this process, by its pid and the
    /// path of its executable (`SignatureCache.signature(of:at:)`): nil when the file there is
    /// not the code the process runs, and then nothing here names a signer or tells its code
    /// from another's.
    func executableSignature(_ reading: (Int32, String) -> CodeSignature?) -> CodeSignature? {
        path.flatMap { reading(pid, $0) }
    }

    /// Who signed the code the process runs, given its executable's signature: no one for a
    /// script or unnamed code.
    func codeSignature(executable: CodeSignature?) -> CodeSignature? {
        switch runs {
        case .itsOwnCode: executable?.located(at: path)
        case .script: CodeSignature(signer: .script)
        case .unnamedCode: CodeSignature(signer: .unnamed)
        }
    }

    /// The executable's signature when it is an interpreter running a script or unnamed code.
    func interpreterSignature(executable: CodeSignature?) -> CodeSignature? {
        interpreter == nil ? nil : executable?.located(at: path)
    }

    /// What tells the code this process runs from another's of its name (`CodeIdentity`),
    /// given its executable's signature: the script's file, or the executable when it runs its
    /// own code. Unnamed code, standard input and a script at a path relative to a working
    /// directory that cannot be read have nothing to tell them apart.
    func identity(executable: CodeSignature?) -> CodeIdentity? {
        if let script {
            guard script.hasPrefix("/") || workingDirectory != nil else { return nil }
            let base = workingDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
            return CodeIdentity.script(at: URL(fileURLWithPath: script, relativeTo: base).absoluteURL.standardized.path)
        }
        return interpreter == nil ? CodeIdentity.of(executable, path: path) : nil
    }

    /// A file inside an npm package is known by the package: "chrome-devtools-mcp"
    /// rather than "main.js". Scoped packages keep their scope; a launcher in .bin is
    /// already named for its command.
    static func scriptName(_ path: String) -> String {
        let components = path.split(separator: "/")
        if let index = components.lastIndex(of: "node_modules"), index + 1 < components.count - 1, components[index + 1] != ".bin" {
            let package = components[index + 1]
            if package.hasPrefix("@"), index + 2 < components.count - 1 {
                return "\(package)/\(components[index + 2])"
            }
            return String(package)
        }
        return String(components.last ?? Substring(path))
    }
}

/// Memory and CPU of one process. The two sources measure memory differently, so the
/// entry says which one it got.
struct ProcessUsage: Equatable, Sendable {
    var memoryBytes: UInt64
    /// CPU time consumed since the process started, user plus system, in seconds. A
    /// percentage is the difference between two readings over the time between them.
    var cpuSeconds: Double
    /// True for the physical footprint, Activity Monitor's Memory column, which libproc
    /// gives for the user's own processes. False for the resident set size `ps` gives
    /// for everyone else's, which also counts pages shared with other processes.
    var memoryIsFootprint: Bool
}

struct ProcessLines: Equatable, Sendable {
    var entries: [Int32: ProcessEntry] = [:]
    /// The process macOS holds responsible for an entry launchd started, when it is another.
    var responsible: [Int32: Int32] = [:]
}

struct ProcessRecords {
    let lines: (Set<Int32>) -> ProcessLines
}

/// What the kernel says of a pid now, which tells whether it still runs the program it was
/// last read as running.
struct RunningProcesses: Sendable {
    /// The path of the pid's executable. Nil when its file is gone, or the process has exited.
    var executable: @Sendable (Int32) -> String?
    /// The kernel's name for the pid's process. Nil when it has exited.
    var commandName: @Sendable (Int32) -> String?
    /// When the pid's process started (`ProcessTable.started`). Nil when it has exited.
    var started: @Sendable (Int32) -> Date?
    /// The kernel's number for the program the pid's process runs
    /// (`ProcessTable.programVersion`), readable for the user's own processes only.
    var programVersion: @Sendable (Int32) -> Int32?
    /// The hash of the code the kernel holds for the process (`RunningCode.State.hash`). Nil
    /// for unsigned code, and for a process the kernel will not describe.
    var codeHash: @Sendable (Int32) -> Data?
    /// What the kernel holds of the code the pid's process runs. Nil when it has exited.
    var code: @Sendable (Int32) -> RunningCode.State? = { _ in nil }

    static let kernel = RunningProcesses(
        executable: { ProcessTable.pidPath($0) }, commandName: { ProcessTable.commandName($0) }, started: { ProcessTable.started($0) },
        programVersion: { ProcessTable.programVersion($0) }, codeHash: { RunningCode.state(of: $0)?.hash }, code: { RunningCode.state(of: $0) })
}

/// Reads every process without privileges. The list, parent, user and start time come
/// from the kinfo_proc sysctl; memory and CPU time come from libproc for the user's own
/// processes, which is all libproc will give an unprivileged caller, and from one run of
/// `ps`, which is setuid root, for the rest.
enum ProcessTable {
    enum ReadError: Error, Equatable, CustomStringConvertible {
        case sysctl(errno: Int32)

        /// What the panel shows.
        var description: String {
            switch self {
            case .sysctl(let errno): "The process table could not be read: \(String(cString: strerror(errno)))."
            }
        }
    }

    /// Every process with its usage. `fallback` is asked once for the pids libproc
    /// would not answer for; the default spawns `ps`, tests pass a table. `reading` is
    /// called once per process, with its pid and its executable's path, to know Apple's
    /// interpreters by their signing identifier; the entry keeps what it gives.
    static func read(
        fallback: ([Int32]) -> [Int32: ProcessUsage] = ProcessUsageFallback.read, reading: (Int32, String) -> SignatureCache.ProcessReading?
    ) throws -> [ProcessEntry] {
        var entries = try list(reading: reading)
        let uid = getuid()
        var missing: [Int32] = []
        for index in entries.indices {
            if entries[index].uid == uid, let usage = ownUsage(pid: entries[index].pid) {
                entries[index].usage = usage
            } else {
                missing.append(entries[index].pid)
            }
        }
        if !missing.isEmpty {
            let filled = fallback(missing)
            for index in entries.indices where entries[index].usage == nil {
                entries[index].usage = filled[entries[index].pid]
            }
        }
        return entries
    }

    /// The kernel's process list. Zombies are left out: they hold nothing and are gone
    /// as soon as their parent notices.
    static func list(reading: (Int32, String) -> SignatureCache.ProcessReading?) throws -> [ProcessEntry] {
        // One argmax-sized scratch buffer for the command lines: allocating a
        // megabyte per process made a sweep of 1,600 take over a second.
        var scratch: [UInt8] = []
        return try kernelRecords().compactMap { entry($0, scratch: &scratch, reading: reading) }
    }

    private static func kernelRecords() throws -> [kinfo_proc] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        let stride = MemoryLayout<kinfo_proc>.stride
        // Processes start between the size query and the read, so ask for room to spare
        // and retry if the table still outgrew the buffer.
        for _ in 0..<4 {
            var length = 0
            guard sysctl(&mib, 4, nil, &length, nil, 0) == 0 else { throw ReadError.sysctl(errno: errno) }
            var buffer = [kinfo_proc](repeating: kinfo_proc(), count: length / stride + 64)
            length = buffer.count * stride
            if sysctl(&mib, 4, &buffer, &length, nil, 0) != 0 {
                if errno == ENOMEM { continue }
                throw ReadError.sysctl(errno: errno)
            }
            buffer.removeLast(buffer.count - length / stride)
            return buffer
        }
        throw ReadError.sysctl(errno: ENOMEM)
    }

    static func records() -> ProcessRecords? {
        records(read: kernelRecords) { Log.app.error("the process table could not be read: \($0, privacy: .public)") }
    }

    /// Whether the last reading of the records failed.
    private static let recordsUnread = OSAllocatedUnfairLock(initialState: false)

    /// `read` gives the kernel's records and `report` takes a failure to read them: the first
    /// of a run of failures, since a caller with nothing to go on asks again every few seconds
    /// for as long as the table cannot be read.
    static func records(read: () throws -> [kinfo_proc], report: (Error) -> Void) -> ProcessRecords? {
        let records: [kinfo_proc]
        do {
            records = try read()
        } catch {
            let isFirst = recordsUnread.withLock { unread in
                defer { unread = true }
                return !unread
            }
            if isFirst { report(error) }
            return nil
        }
        recordsUnread.withLock { $0 = false }
        var byPid: [Int32: kinfo_proc] = [:]
        for record in records where Int32(record.kp_proc.p_stat) != SZOMB { byPid[record.kp_proc.p_pid] = record }
        return ProcessRecords { pids in
            var scratch: [UInt8] = []
            return lines(of: pids, in: byPid, parent: { $0.kp_eproc.e_ppid }, entry: { entry($0, scratch: &scratch, reading: { _, _ in nil }) },
                         responsible: ResponsibleProcess.pid(for:))
        }
    }

    /// Each pid's line: the process, every ancestor up to the one launchd started, and for that
    /// one, the process macOS holds responsible for it. Which of them names the app depends on
    /// signatures read later (`ProcessSnapshot.app`), so the whole line is read. The lines are
    /// walked through one reading of every process's record (`records`, by pid, with no
    /// zombies), as the full list is, so a process that exits while they are read keeps its place
    /// on them; then `entry` reads the rest of each process on a line.
    static func lines<Record>(
        of pids: Set<Int32>, in records: [Int32: Record], parent: (Record) -> Int32,
        entry: (Record) -> ProcessEntry?, responsible: (Int32) -> Int32?
    ) -> ProcessLines {
        var lines = ProcessLines()
        var walked: [Int32: Record] = [:]
        var pending = Array(pids)
        while let pid = pending.popLast() {
            guard walked[pid] == nil, let record = records[pid] else { continue }
            walked[pid] = record
            let parentPid = parent(record)
            if parentPid > 1 {
                if parentPid != pid { pending.append(parentPid) }
            } else if let owner = responsible(pid) {
                lines.responsible[pid] = owner
                pending.append(owner)
            }
        }
        // The owners first: one may be exiting, and its record alone names it only by the
        // kernel's name, cut at 16 characters.
        let owners = pids.filter { walked[$0] != nil }
        for pid in owners + walked.keys.filter({ !pids.contains($0) }) { lines.entries[pid] = walked[pid].flatMap(entry) }
        return lines
    }

    private static func entry(_ info: kinfo_proc, scratch: inout [UInt8], reading: (Int32, String) -> SignatureCache.ProcessReading?) -> ProcessEntry? {
        guard Int32(info.kp_proc.p_stat) != SZOMB else { return nil }
        let pid = info.kp_proc.p_pid
        let command = commandName(of: info)
        let path = pidPath(pid)
        // KERN_PROCARGS2 refuses other users' processes, so only ask for our own.
        let own = pid > 0 && info.kp_eproc.e_ucred.cr_uid == getuid()
        let line = own ? commandLine(pid: pid, scratch: &scratch) : nil
        let arguments = line?.arguments
        let file = path.flatMap { reading(pid, $0) }
        // The kernel's NODEV stands where a process has no controlling terminal.
        let standardInputIsTerminal = own ? self.standardInputIsTerminal(pid: pid, hasTerminal: info.kp_eproc.e_tdev != -1) : nil
        let named = ProcessEntry.name(
            path: path, arguments: arguments, command: command, signature: file?.signature,
            startedByLaunchd: info.kp_eproc.e_ppid == 1, standardInputIsTerminal: standardInputIsTerminal, startedFrom: line?.startedFrom)
        return ProcessEntry(
            pid: pid, parentPid: info.kp_eproc.e_ppid, uid: info.kp_eproc.e_ucred.cr_uid,
            name: named.name, path: path, program: named.program, runs: named.runs, script: named.script, arguments: arguments,
            startedFrom: line?.startedFrom, standardInputIsTerminal: standardInputIsTerminal, workingDirectory: own ? workingDirectory(pid: pid) : nil,
            started: started(of: info), fileSignature: file?.signature, differsFromFile: file?.differsFromFile ?? false)
    }

    /// Whether the process's standard input is a terminal, or was one the process has set
    /// aside. A shell someone types into reads a file in place of the terminal while a
    /// command of theirs does (`while read … done < file`), and keeps the terminal on a
    /// descriptor of its own until the command is done; a shell given its commands by a file
    /// or a pipe holds no terminal past its standard error. So with a standard input that is
    /// no terminal, a terminal on any later descriptor counts, looked for only in a process
    /// that has a controlling terminal (`hasTerminal`). Nil when the process cannot be asked:
    /// the kernel answers only for the user's own processes.
    static func standardInputIsTerminal(pid: Int32, hasTerminal: Bool) -> Bool? {
        guard let isTerminal = isTerminal(STDIN_FILENO, of: pid) else { return nil }
        guard !isTerminal, hasTerminal else { return isTerminal }
        let stride = MemoryLayout<proc_fdinfo>.stride
        // Room for a few more than it has now, should it open one in between.
        let count = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)) / stride + 8
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        let listed = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(count * stride))) / stride
        return descriptors.prefix(max(listed, 0)).contains { descriptor in
            descriptor.proc_fd > STDERR_FILENO && descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE)
                && self.isTerminal(descriptor.proc_fd, of: pid) == true
        }
    }

    /// Whether a descriptor of the process is a terminal: a character device under a
    /// terminal's name (`/dev/ttys003`) or the console. False for any other file, and for a
    /// pipe, a socket or none, which PROC_PIDFDVNODEPATHINFO refuses alike. Nil when the
    /// process cannot be asked.
    private static func isTerminal(_ descriptor: Int32, of pid: Int32) -> Bool? {
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        guard proc_pidfdinfo(pid, descriptor, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return errno == EBADF ? false : nil }
        guard info.pvip.vip_vi.vi_stat.vst_mode & S_IFMT == S_IFCHR else { return false }
        let path = withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return path.hasPrefix("/dev/tty") || path == "/dev/console"
    }

    /// The current directory, through PROC_PIDVNODEPATHINFO, which answers only for the
    /// user's own processes.
    static func workingDirectory(pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return path.isEmpty ? nil : path
    }

    private static let argumentsMaximum: Int = {
        var value: Int32 = 0
        var length = MemoryLayout<Int32>.size
        sysctlbyname("kern.argmax", &value, &length, nil, 0)
        return Int(max(value, 4096))
    }()

    /// The command line, through KERN_PROCARGS2, which answers only for the user's own
    /// processes. The buffer holds argc, the executable path, NULs padding the path to a
    /// multiple of the pointer size, then the arguments and the environment, all
    /// NUL-separated. The executable path is the one the kernel was given to start the
    /// program from, which a process that writes over its arguments leaves as it is.
    /// `scratch` is made argmax-sized on first use, so a caller that reads no one's command
    /// line never pays for it.
    static func commandLine(pid: Int32, scratch: inout [UInt8]) -> (startedFrom: String, arguments: [String])? {
        if scratch.isEmpty { scratch = [UInt8](repeating: 0, count: argumentsMaximum) }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var length = scratch.count
        guard sysctl(&mib, 3, &scratch, &length, nil, 0) == 0, length > MemoryLayout<Int32>.size else { return nil }
        return parseCommandLine(scratch.prefix(length))
    }

    static func parseCommandLine(_ bytes: ArraySlice<UInt8>) -> (startedFrom: String, arguments: [String])? {
        guard bytes.count > 4 else { return nil }
        let argc = Int(bytes[bytes.startIndex..<bytes.startIndex + 4].withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        let path = bytes.startIndex + 4
        var cursor = path
        while cursor < bytes.endIndex, bytes[cursor] != 0 { cursor += 1 }
        let startedFrom = String(decoding: bytes[path..<cursor], as: UTF8.self)
        // Skip the padding by its length, not by skipping NULs: an empty argv[0] is a NUL too. If
        // that length holds a byte other than NUL, the path was not padded as expected and the
        // NULs are skipped instead, which reads a non-empty argv[0] but takes an empty one for
        // padding.
        let pointer = MemoryLayout<UnsafeRawPointer>.size
        let padded = path + (cursor - path + 1 + pointer - 1) / pointer * pointer
        if padded <= bytes.endIndex, bytes[cursor..<padded].allSatisfy({ $0 == 0 }) {
            cursor = padded
        } else {
            while cursor < bytes.endIndex, bytes[cursor] == 0 { cursor += 1 }
        }
        var arguments: [String] = []
        while arguments.count < argc, cursor < bytes.endIndex {
            let start = cursor
            while cursor < bytes.endIndex, bytes[cursor] != 0 { cursor += 1 }
            arguments.append(String(decoding: bytes[start..<cursor], as: UTF8.self))
            cursor += 1
        }
        return (startedFrom, arguments)
    }

    private static func commandName(of info: kinfo_proc) -> String {
        withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// The kernel's name for a process: the file name of the program it last started, cut to
    /// `MAXCOMLEN` bytes. Nil when it has exited.
    static func commandName(_ pid: Int32) -> String? { record(of: pid).map(commandName(of:)) }

    /// When the process that has `pid` now started, exactly as its entry in the list says. A pid
    /// is given again once its process is gone; with its start time it names one process. Nil
    /// when it has exited.
    static func started(_ pid: Int32) -> Date? { record(of: pid).map(started(of:)) }

    /// The kernel's number for the program `pid` runs. A process gets a new one when it
    /// starts and each time it replaces itself with a program, the same file included; one
    /// that rewrites its command line, as a program that sets its title does, keeps its own.
    /// It is the version in the process's audit token, read through its task's name, which
    /// the kernel gives for the user's own processes only: nil for another's, and when it
    /// has exited.
    static func programVersion(_ pid: Int32) -> Int32? {
        var task = mach_port_name_t(MACH_PORT_NULL)
        guard task_name_for_pid(mach_task_self_, pid, &task) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, task) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(task, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count) }
        }
        return result == KERN_SUCCESS ? audit_token_to_pidversion(token) : nil
    }

    private static func started(of info: kinfo_proc) -> Date {
        let started = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: Double(started.tv_sec) + Double(started.tv_usec) / 1_000_000)
    }

    private static func record(of pid: Int32) -> kinfo_proc? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var length = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &length, nil, 0) == 0, length > 0, Int32(info.kp_proc.p_stat) != SZOMB else { return nil }
        return info
    }

    /// The name the kernel gives a process running the file at `path`.
    static func commandName(ofExecutable path: String) -> String {
        String(decoding: URL(fileURLWithPath: path).lastPathComponent.utf8.prefix(Int(MAXCOMLEN)), as: UTF8.self)
    }

    static func pidPath(_ pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cBuffer: buffer)
    }

    /// Footprint and CPU time from libproc. Fails with EPERM for other users' processes.
    static func ownUsage(pid: Int32) -> ProcessUsage? {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            proc_pid_rusage(pid, RUSAGE_INFO_V4, UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: rusage_info_t?.self))
        }
        guard status == 0 else { return nil }
        return ProcessUsage(
            memoryBytes: info.ri_phys_footprint,
            cpuSeconds: machSeconds(info.ri_user_time + info.ri_system_time),
            memoryIsFootprint: true)
    }

    /// The rusage times are in Mach absolute units, not nanoseconds: on Apple silicon
    /// one unit is 125/3 ns.
    private static let timebase: (numer: Double, denom: Double) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (Double(info.numer), Double(info.denom))
    }()

    private static func machSeconds(_ units: UInt64) -> Double {
        Double(units) * timebase.numer / timebase.denom / 1_000_000_000
    }
}

/// Usage of the processes libproc will not describe, through `ps`. It is setuid root, so
/// it reads every process; one run takes about 50 ms for 1,600 processes.
enum ProcessUsageFallback {
    static func read(pids: [Int32]) -> [Int32: ProcessUsage] { read(pids: pids, limit: SystemCommand.limit) }

    /// Empty when `ps` cannot start or does not finish within `limit`: the usage is then not
    /// known, and the next reading asks again.
    static func read(pids: [Int32], limit: TimeInterval) -> [Int32: ProcessUsage] {
        do {
            let output = try SystemCommand.run("/bin/ps", ["-axo", "pid=,rss=,time="], limit: limit).stdout
            let wanted = Set(pids)
            return parse(String(decoding: output, as: UTF8.self)).filter { wanted.contains($0.key) }
        } catch is SystemCommand.TimedOut {
            Log.app.error("ps did not finish within \(Int(limit)) seconds")
        } catch {
            Log.app.error("ps failed to start: \(error, privacy: .public)")
        }
        return [:]
    }

    /// Lines of `ps -axo pid=,rss=,time=`: pid, resident kilobytes, cumulative CPU time.
    static func parse(_ output: String) -> [Int32: ProcessUsage] {
        var usage: [Int32: ProcessUsage] = [:]
        for line in output.split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count == 3, let pid = Int32(fields[0]), let kilobytes = UInt64(fields[1]),
                  let seconds = seconds(fromTime: fields[2]) else { continue }
            usage[pid] = ProcessUsage(memoryBytes: kilobytes * 1024, cpuSeconds: seconds, memoryIsFootprint: false)
        }
        return usage
    }

    /// `ps` prints CPU time as [[dd-]hh:]mm:ss.cc.
    static func seconds(fromTime text: Substring) -> Double? {
        var days = 0.0
        var rest = text
        if let dash = rest.firstIndex(of: "-") {
            guard let value = Double(rest[..<dash]) else { return nil }
            days = value
            rest = rest[rest.index(after: dash)...]
        }
        let parts = rest.split(separator: ":").map { Double($0) }
        guard parts.count >= 2, parts.count <= 3, parts.allSatisfy({ $0 != nil }) else { return nil }
        let values = parts.map { $0! }
        let hours = values.count == 3 ? values[0] : 0
        let minutes = values[values.count - 2]
        let seconds = values[values.count - 1]
        return ((days * 24 + hours) * 60 + minutes) * 60 + seconds
    }
}
