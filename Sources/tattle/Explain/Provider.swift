import AppKit
import os

/// Something that turns a prompt into raw model output.
protocol ExplainProvider: Sendable {
    func explain(_ prompt: String) async throws -> String
}

enum ProviderError: Error, Equatable {
    case notConfigured
    case timedOut
    /// The command wrote more than `ShellProvider.outputLimit` to stdout and stderr together.
    case tooMuchOutput
    case failed(status: Int32, stderr: String)
    case cannotDisclaim
}

/// Runs a shell command with the prompt on stdin and reads the answer from stdout. The
/// command runs in the user's login shell, which is not interactive: a PATH set in
/// `.zprofile` applies and one set only in `.zshrc` does not, so the command must work from
/// a login shell. It runs in a fresh empty directory so agent CLIs with a sandbox have
/// nothing to look at. `{schema}` in the command is replaced with the output contract,
/// shell-quoted.
struct ShellProvider: ExplainProvider {
    var command: String
    var timeout: TimeInterval = 120
    /// The most of the command's stdout and stderr together that is kept. A command past it
    /// is ended, as at the timeout: the timeout bounds the time, and a pipe fills at
    /// gigabytes a second.
    var outputLimit = 4 << 20
    /// The user's shell. Tests name another.
    var shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"

    struct Preset: Identifiable, Sendable {
        let id: String
        let name: String
        let command: String
    }

    static let presets = [
        Preset(id: "claude", name: "Claude Code",
               // Not --bare: that mode reads no OAuth credentials, only an API key. User
               // settings are skipped so the user's hooks and plugins do not run for an
               // explain call; measured, that is a fifteenth of the cost and a third of
               // the time. A call leaves no transcript and starts none of the account's
               // connectors. The empty system prompt replaces Claude Code's own, which
               // carries the home path. The CLI still adds the account's email address and
               // a description of the system to the request. On a subscription no flag
               // removes them; --bare does, with an API key.
               command: "claude -p --setting-sources project,local --no-session-persistence --strict-mcp-config --system-prompt \"\" --tools \"\" --permission-prompts none --output-format json --json-schema {schema}"),
        Preset(id: "codex", name: "Codex",
               // The shell and view_image read the disk, web search and apps reach out,
               // spawn_agent starts agents, and the user's config could add MCP servers: all
               // off. Codex's list of models gives the model exec whatever the flags say; with
               // code_mode_host off, every call to it is refused. Codex would also send the home
               // path, in the list of installed skills, and the folder, shell, date and time
               // zone, report usage and keep a transcript. Its own instructions and the user's
               // ~/.codex/AGENTS.md are still sent. Each tool is switched off with --disable, at
               // which a version that does not know the name ends (`isUnknownToCodex`). It would
               // pass over the same name given with -c, and the tool could stay on.
               command: "codex exec --skip-git-repo-check --ephemeral --ignore-user-config --disable shell_tool --disable view_image --disable multi_agent --disable apps --disable plugins --disable image_generation --disable code_mode_host --disable goals --disable sleep_tool -c web_search=disabled -c agents.enabled=false -c skills.include_instructions=false -c include_environment_context=false -c include_permissions_instructions=false -c include_collaboration_mode_instructions=false -c analytics.enabled=false --sandbox read-only -"),
        Preset(id: "ollama", name: "Ollama",
               command: "ollama run llama3.2 --format json"),
    ]

    func explain(_ prompt: String) async throws -> String {
        let command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { throw ProviderError.notConfigured }
        let expanded = command.replacingOccurrences(of: "{schema}", with: Self.shellQuote(OutputContract.schema))
        let (shell, timeout, outputLimit) = (shell, timeout, outputLimit)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try Self.run(shell: shell, command: expanded, input: prompt, timeout: timeout, outputLimit: outputLimit)
                })
            }
        }
    }

    /// A login shell runs the command. csh and tcsh take -l only when it is the one flag, and
    /// read ~/.cshrc, where their PATH is set, for every shell, so they run it without.
    static func shellArguments(shell: String, command: String) -> [String] {
        ["csh", "tcsh"].contains(URL(fileURLWithPath: shell).lastPathComponent) ? ["-c", command] : ["-l", "-c", command]
    }

    private static let running = RunningCommands()

    private static func run(shell: String, command: String, input: String, timeout: TimeInterval, outputLimit: Int) throws -> String {
        running.begin()
        // Last of the defers below, so once the folder is removed.
        defer { running.end() }
        let workDir = FileManager.default.temporaryDirectory
            .appending(path: "tattle-explain-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let queue = kqueue()
        guard queue != -1 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(queue) }
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        let pid = try spawn(shell, shellArguments(shell: shell, command: command), in: workDir.path, stdin: stdin, stdout: stdout, stderr: stderr)
        running.add(pid)
        let result = exchange(with: pid, on: queue, input: Data(input.utf8), stdin: stdin.fileHandleForWriting,
                              stdout: stdout.fileHandleForReading, stderr: stderr.fileHandleForReading,
                              until: .now() + timeout, limit: outputLimit)
        running.remove(pid)
        let status = reap(pid)

        guard !result.overflowed else { throw ProviderError.tooMuchOutput }
        guard result.exited else { throw ProviderError.timedOut }
        guard status == 0 else {
            var message = String(decoding: result.errors, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if message.isEmpty {
                message = failureMessage(in: String(decoding: result.output, as: UTF8.self))
            }
            throw ProviderError.failed(status: status, stderr: message)
        }
        return String(decoding: result.output, as: UTF8.self)
    }

    /// Writes `input` to the command and reads its stdout and stderr until it exits, the
    /// deadline passes or the two together pass `limit`. Then it kills the command and its
    /// process group, which ends whatever the command left running in it. A process that left the group, as
    /// a daemonizing helper does, can hold a pipe open long after the command is gone, so
    /// nothing here waits on a pipe: the descriptors are non-blocking, and one kqueue watches
    /// them and the exit with the deadline as its timeout.
    private static func exchange(with pid: pid_t, on queue: Int32, input: Data, stdin: FileHandle,
                                 stdout: FileHandle, stderr: FileHandle,
                                 until deadline: DispatchTime, limit: Int) -> (output: Data, errors: Data, exited: Bool, overflowed: Bool) {
        for handle in [stdin, stdout, stderr] {
            _ = fcntl(handle.fileDescriptor, F_SETFL, fcntl(handle.fileDescriptor, F_GETFL) | O_NONBLOCK)
        }
        // A command may answer without reading all of its input. The write then fails with
        // EPIPE rather than raising SIGPIPE, which would end the app, and the answer counts.
        _ = fcntl(stdin.fileDescriptor, F_SETNOSIGPIPE, 1)

        func watch(_ ident: Int32, _ filter: Int32, _ flags: Int32 = EV_ADD, _ fflags: UInt32 = 0) -> kevent {
            kevent(ident: UInt(ident), filter: Int16(filter), flags: UInt16(flags), fflags: fflags, data: 0, udata: nil)
        }
        var changes = [watch(pid, EVFILT_PROC, EV_ADD, NOTE_EXIT), watch(stdin.fileDescriptor, EVFILT_WRITE),
                       watch(stdout.fileDescriptor, EVFILT_READ), watch(stderr.fileDescriptor, EVFILT_READ)]
        var events = Array(repeating: kevent(), count: changes.count)
        var unsent = input, writing: FileHandle? = stdin
        var output = Data(), errors = Data()
        var exited = false, overflowed = false
        while !exited && !overflowed {
            let now = DispatchTime.now()
            guard now < deadline else { break }
            let left = deadline.uptimeNanoseconds - now.uptimeNanoseconds
            var wait = timespec(tv_sec: Int(left / 1_000_000_000), tv_nsec: Int(left % 1_000_000_000))
            let count = kevent(queue, changes, Int32(changes.count), &events, Int32(events.count), &wait)
            changes.removeAll()
            for event in events.prefix(Int(max(count, 0))) {
                switch Int32(event.filter) {
                case EVFILT_PROC:
                    // The exit, or ESRCH if the command had already exited when it was watched.
                    exited = true
                case EVFILT_WRITE:
                    if let handle = writing, !send(&unsent, to: handle) {
                        try? handle.close()
                        writing = nil
                    }
                default:
                    let room = limit - output.count - errors.count
                    let state = event.ident == UInt(stdout.fileDescriptor)
                        ? receive(from: stdout, into: &output, room: room) : receive(from: stderr, into: &errors, room: room)
                    switch state {
                    case .open: break
                    case .closed: changes.append(watch(Int32(event.ident), EVFILT_READ, EV_DELETE))
                    case .full: overflowed = true
                    }
                }
            }
        }
        // The command is still unreaped, so its pid and its group id name only its own. The
        // command itself is killed apart from its group, which it can have left.
        _ = killpg(pid, SIGKILL)
        _ = kill(pid, SIGKILL)
        try? writing?.close()
        // What the command wrote before it exited is already in the pipes.
        if !overflowed, receive(from: stdout, into: &output, room: limit - output.count - errors.count) == .full { overflowed = true }
        if !overflowed, receive(from: stderr, into: &errors, room: limit - output.count - errors.count) == .full { overflowed = true }
        return (output, errors, exited, overflowed)
    }

    /// Writes as much of `unsent` as the pipe takes now. False once all of it is written or
    /// the command has closed its end.
    private static func send(_ unsent: inout Data, to handle: FileHandle) -> Bool {
        while !unsent.isEmpty {
            let count = unsent.withUnsafeBytes { write(handle.fileDescriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                unsent.removeFirst(count)
            } else if errno != EINTR {
                return errno == EAGAIN
            }
        }
        return false
    }

    private enum PipeState { case open, closed, full }

    /// Reads what the pipe holds now, keeping at most `room` bytes: `.full` when it held more,
    /// `.closed` once every writer has closed its end.
    private static func receive(from handle: FileHandle, into data: inout Data, room: Int) -> PipeState {
        var buffer = [UInt8](repeating: 0, count: 65536)
        var room = room
        while true {
            let count = read(handle.fileDescriptor, &buffer, buffer.count)
            if count > room {
                data.append(contentsOf: buffer[..<max(room, 0)])
                return .full
            } else if count > 0 {
                data.append(contentsOf: buffer[..<count])
                room -= count
            } else if count == 0 || errno != EINTR {
                return count == -1 && errno == EAGAIN ? .open : .closed
            }
        }
    }

    /// Starts `path` with posix_spawn: Process cannot put the child in a group of its own
    /// before it runs, and setting it afterwards races the child's own children.
    private static func spawn(_ path: String, _ arguments: [String], in directory: String,
                              stdin: Pipe, stdout: Pipe, stderr: Pipe) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, stdin.fileHandleForReading.fileDescriptor, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout.fileHandleForWriting.fileDescriptor, 1)
        posix_spawn_file_actions_adddup2(&actions, stderr.fileHandleForWriting.fileDescriptor, 2)
        posix_spawn_file_actions_addchdir(&actions, directory)

        // Every other descriptor closed, and signals as a fresh process has them, as
        // Process does.
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var all = sigset_t(), none = sigset_t()
        sigfillset(&all)
        sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                    | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
                                                    | POSIX_SPAWN_START_SUSPENDED))
        // Whatever chooses this command can be changed by any process of the user's, so it
        // must not hold the permissions the user gave Tattle. It starts suspended, so that
        // can be confirmed before any of its code runs (ADR-0004).
        guard ResponsibleProcess.disclaim(&attributes) else { throw ProviderError.cannotDisclaim }

        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, path, &actions, &attributes, argv, environ)
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        // The parent keeps only its own ends, or the reads never see end of file.
        try? stdin.fileHandleForReading.close()
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()
        try release(pid)
        return pid
    }

    /// Lets `pid`, started suspended, run if macOS charges it to itself. Otherwise none of its
    /// code has run: it is killed and reaped here, and the call throws.
    static func release(_ pid: pid_t) throws {
        guard ResponsibleProcess.chargedTo(pid) == pid else {
            end(pid)
            throw ProviderError.cannotDisclaim
        }
        _ = kill(pid, SIGCONT)
    }

    /// Kills `pid`, a child started suspended and not let run, and reaps it. A kill does not
    /// resume the child: it wakes the child's thread, and one that arrives before that thread
    /// has gone to sleep for the suspension wakes nothing, so the thread then sleeps with the
    /// kill pending. The kill is sent again until the child is gone; the child stays suspended
    /// throughout, so none of its code runs.
    static func end(_ pid: pid_t, kill: (pid_t, Int32) -> Int32 = Darwin.kill) {
        var status: Int32 = 0
        while true {
            _ = kill(pid, SIGKILL)
            let again = DispatchTime.now() + killInterval
            repeat {
                let result = waitpid(pid, &status, WNOHANG)
                // Reaped, or not a child of this process to wait for.
                if result == pid || (result == -1 && errno != EINTR) { return }
                usleep(200)
            } while DispatchTime.now() < again
        }
    }

    /// How long a kill is given to end a suspended child before it is sent again.
    private static let killInterval = DispatchTimeInterval.milliseconds(10)

    /// Reaps `pid` and returns its exit code, or the signal that ended it, as Process
    /// reports them.
    private static func reap(_ pid: pid_t) -> Int32 {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : signal
    }

    /// Whether a failed command's message is Codex's own about a feature it does not know, one
    /// the preset switches off: "Error: Unknown feature flag: sleep_tool".
    static func isUnknownToCodex(_ message: String) -> Bool {
        guard let told = message.range(of: "Unknown feature flag: "), let codex = presets.first(where: { $0.id == "codex" }) else { return false }
        let feature = message[told.upperBound...].prefix { !$0.isWhitespace }
        return codex.command.contains(" --disable \(feature) ")
    }

    /// Agent CLIs report errors on stdout inside their JSON envelope ("Not logged in").
    static func failureMessage(in stdout: String) -> String {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = trimmed.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let result = object["result"] as? String, !result.isEmpty {
            return result
        }
        return String(trimmed.suffix(300))
    }

    static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// The commands of the calls in flight, ended when the app quits: no one is left to read their
/// answers, and the folder each runs in is Tattle's to remove.
private final class RunningCommands: Sendable {
    /// Commands not reaped yet, so each pid names only its own.
    private let pids = OSAllocatedUnfairLock<Set<pid_t>>(initialState: [])
    private let calls = DispatchGroup()
    /// How long quitting waits for the calls to finish.
    private static let patience: TimeInterval = 2

    init() {
        // The process exits once the observers return, so all is done before this one does.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [self] _ in endAll() }
    }

    func begin() { calls.enter() }
    func end() { calls.leave() }
    func add(_ pid: pid_t) { pids.withLock { _ = $0.insert(pid) } }
    /// Before `pid` is reaped: after it, the number can be another process's.
    func remove(_ pid: pid_t) { pids.withLock { _ = $0.remove(pid) } }

    /// Kills each command with its process group. Its call then ends as at any exit, on its own
    /// thread, and removes the folder. Repeated until every call has ended, for one that had
    /// not started its command yet.
    private func endAll() {
        let deadline = Date().addingTimeInterval(Self.patience)
        repeat {
            pids.withLock { pids in
                for pid in pids {
                    _ = killpg(pid, SIGKILL)
                    _ = kill(pid, SIGKILL)
                }
            }
        } while calls.wait(timeout: .now() + .milliseconds(20)) == .timedOut && Date() < deadline
    }
}
