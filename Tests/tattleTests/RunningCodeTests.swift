import XCTest
@testable import tattle

/// A signature is read from the file at a process's path, and counts for the process only
/// while that file is the code it runs.
final class RunningCodeTests: XCTestCase {
    // MARK: - On this machine

    /// A copy of one of Apple's programs, run from a folder of the test's own, with another
    /// file renamed over its path while it runs: what a program does to read as the signer of
    /// a file it is not, and what an update in place does to an app that is open.
    func testAFileRenamedOverARunningProgramDoesNotVouchForIt() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "tattle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tool = folder.appending(path: "tool")
        func put(_ source: String) throws {
            let staged = folder.appending(path: "staged")
            try FileManager.default.copyItem(atPath: source, toPath: staged.path)
            XCTAssertEqual(rename(staged.path, tool.path), 0, "errno \(errno)")
        }
        try put("/bin/sleep")
        let process = Process()
        process.executableURL = tool
        process.arguments = ["600"]
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        let pid = process.processIdentifier
        let path = try XCTUnwrap(ProcessTable.pidPath(pid))
        XCTAssertFalse(ApplesProgram.isInstalled(at: path))
        let cache = SignatureCache()

        let own = try XCTUnwrap(cache.signature(of: pid, at: path))
        XCTAssertEqual(own.signer, .apple)
        XCTAssertEqual(own.identifier, "com.apple.sleep")
        XCTAssertEqual(cache.signature(of: pid, at: path), own, "and at the next reading")

        try put("/bin/cat")
        XCTAssertEqual(ProcessTable.pidPath(pid), path, "the kernel names the same path")
        XCTAssertEqual(cache.signature(at: path)?.identifier, "com.apple.cat", "the file reads as what is there now")
        XCTAssertNil(cache.signature(of: pid, at: path), "which is not what the process runs")
        XCTAssertTrue(cache.reading(of: pid, at: path).differsFromFile, "and the kernel holds the code it runs as it was signed")
        XCTAssertNil(cache.signature(of: pid, at: path), "nor at the next reading")
        XCTAssertNil(SignatureCache().signature(of: pid, at: path), "nor to a reader that never saw the first file")

        try put("/bin/sleep")
        XCTAssertEqual(cache.signature(of: pid, at: path), own, "the same build back in its place")

        try put("/bin/cat")
        XCTAssertNil(cache.signature(of: pid, at: path))
        process.terminate()
        waitForExit(process)
        XCTAssertEqual(cache.signature(of: pid, at: path)?.identifier, "com.apple.cat", "a process that has ended reads as its file")
    }

    /// Two programs of the test's own, signed ad hoc, the second renamed over the first while
    /// it runs: neither names a signer, and each is known to the rules by its code's hash.
    func testAnAdHocFileRenamedOverARunningAdHocProgramIsNotItsCode() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "tattle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/cc"), "no compiler here")
        func built(_ name: String, exit code: Int) throws -> String {
            let source = folder.appending(path: "\(name).c"), program = folder.appending(path: name)
            try Data("#include <unistd.h>\nint main(void) { sleep(600); return \(code); }\n".utf8).write(to: source)
            for (tool, arguments) in [("/usr/bin/cc", ["-o", program.path, source.path]), ("/usr/bin/codesign", ["--force", "--sign", "-", program.path])] {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: tool)
                process.arguments = arguments
                process.standardError = FileHandle.nullDevice
                try process.run()
                if waitForExit(process) { XCTAssertEqual(process.terminationStatus, 0, "\(tool) \(arguments)") }
            }
            return program.path
        }
        let one = try built("one", exit: 1), two = try built("two", exit: 2)
        let tool = folder.appending(path: "tool")
        func put(_ source: String) throws {
            let staged = folder.appending(path: "staged")
            try FileManager.default.copyItem(atPath: source, toPath: staged.path)
            XCTAssertEqual(rename(staged.path, tool.path), 0, "errno \(errno)")
        }
        try put(one)
        let process = Process()
        process.executableURL = tool
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        let pid = process.processIdentifier
        let path = try XCTUnwrap(ProcessTable.pidPath(pid))

        let unchecked = SignatureCache(matchesFile: { _ in XCTFail("the kernel's hash is the file's, which needs no check"); return false })
        let own = try XCTUnwrap(unchecked.signature(of: pid, at: path))
        XCTAssertEqual(own.signer, .adHoc)
        XCTAssertEqual(own.codeHash, CodeSignature.read(path: one).codeHash)
        XCTAssertEqual(RunningCode.state(of: pid)?.hash.map { $0.map { String(format: "%02x", $0) }.joined() }, own.codeHash)

        let cache = SignatureCache()
        XCTAssertEqual(cache.signature(of: pid, at: path), own)
        try put(two)
        XCTAssertEqual(cache.signature(at: path)?.codeHash, CodeSignature.read(path: two).codeHash, "the file reads as what is there now")
        XCTAssertNotEqual(cache.signature(at: path)?.codeHash, own.codeHash)
        XCTAssertNil(cache.signature(of: pid, at: path), "which is not what the process runs")
        XCTAssertTrue(cache.reading(of: pid, at: path).differsFromFile)
        XCTAssertNil(cache.signature(of: pid, at: path), "nor at the next reading")
        try put(one)
        XCTAssertEqual(cache.signature(of: pid, at: path), own, "the same build back in its place")
        try put(two)
        process.terminate()
        waitForExit(process)
        XCTAssertEqual(cache.signature(of: pid, at: path)?.codeHash, CodeSignature.read(path: two).codeHash, "a process that has ended reads as its file")
    }

    /// A universal file as the compiler leaves it: the linker signs the arm64 slice ad hoc and
    /// leaves the x86_64 one unsigned. Run as x86_64, the process is unsigned code of a file
    /// that reads ad hoc signed, and nothing has touched the file.
    func testAnUntouchedUniversalFileRunAsItsUnsignedSliceReadsAsItsFile() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "tattle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/cc"), "no compiler here")
        func ran(_ tool: String, _ arguments: [String]) throws -> Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardError = FileHandle.nullDevice
            try process.run()
            return waitForExit(process) && process.terminationStatus == 0
        }
        try XCTSkipUnless(try ran("/usr/bin/arch", ["-x86_64", "/usr/bin/true"]), "x86_64 code does not run here")
        let source = folder.appending(path: "tool.c"), tool = folder.appending(path: "tool")
        try Data("#include <unistd.h>\nint main(void) { sleep(600); return 0; }\n".utf8).write(to: source)
        try XCTSkipUnless(try ran("/usr/bin/cc", ["-arch", "arm64", "-arch", "x86_64", "-o", tool.path, source.path]), "the compiler builds no universal file here")
        let file = CodeSignature.read(path: tool.path)

        let native = try ran("/usr/bin/arch", ["-arm64", "/usr/bin/true"]) ? ["-arm64"] : []
        for architecture in native + ["-x86_64"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/arch")
            process.arguments = [architecture, tool.path]
            try process.run()
            defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
            let pid = process.processIdentifier
            // arch replaces itself with the tool, which takes a moment under translation.
            let deadline = Date().addingTimeInterval(30)
            while ProcessTable.pidPath(pid).map({ URL(fileURLWithPath: $0).lastPathComponent }) != "tool", Date() < deadline { usleep(20_000) }
            let path = try XCTUnwrap(ProcessTable.pidPath(pid))
            XCTAssertEqual(URL(fileURLWithPath: path).lastPathComponent, "tool")

            let reading = SignatureCache().reading(of: pid, at: path)
            XCTAssertFalse(reading.differsFromFile, "\(architecture): the file is as it was when the process started")
            XCTAssertEqual(reading.signature, file, architecture)
            XCTAssertEqual(CodeIdentity.of(reading.signature, path: path), CodeIdentity.of(file, path: path), architecture)
        }
    }

    /// A program of the test's own in `folder`, built from `source` and signed ad hoc when asked.
    private func built(_ name: String, in folder: URL, source: String, architectures: [String] = [], signed: Bool = true) throws -> URL {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/cc"), "no compiler here")
        let file = folder.appending(path: "\(name).c"), program = folder.appending(path: name)
        try Data(source.utf8).write(to: file)
        var steps = [("/usr/bin/cc", architectures.flatMap { ["-arch", $0] } + ["-o", program.path, file.path])]
        if signed { steps.append(("/usr/bin/codesign", ["--force", "--sign", "-", program.path])) }
        for (tool, arguments) in steps {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardError = FileHandle.nullDevice
            try process.run()
            if waitForExit(process) { try XCTSkipUnless(process.terminationStatus == 0, "\(tool) \(arguments) failed here") }
        }
        return program
    }

    /// A process that has ended runs nothing to check a file against. What the kernel held of
    /// its code while it ran, read before it ended, says whether the file at its path now is
    /// the code it ran: a program can rename a signed file over its own path and exit.
    func testAFileRenamedOverAProgramThatHasEndedDoesNotVouchForIt() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "tattle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sleeps = "#include <unistd.h>\nint main(void) { sleep(600); return 0; }\n"
        let adHoc = try built("adhoc", in: folder, source: sleeps)
        let unsigned = try built("unsigned", in: folder, source: sleeps, architectures: ["x86_64"], signed: false)
        let x86 = FileManager.default.isExecutableFile(atPath: "/usr/bin/arch") && (try? ran("/usr/bin/arch", ["-x86_64", "/usr/bin/true"])) == true

        // What the program is at first, and the file renamed over it while it runs.
        var cases = [(first: "/bin/sleep", then: "/bin/cat", label: "Apple's file over Apple's"),
                     (first: adHoc.path, then: "/bin/cat", label: "Apple's file over an ad hoc program")]
        if x86 { cases.append((first: unsigned.path, then: "/bin/cat", label: "Apple's file over an unsigned program")) }
        for (index, each) in cases.enumerated() {
            let tool = folder.appending(path: "tool-\(index)")
            func put(_ source: String) throws {
                let staged = folder.appending(path: "staged")
                try FileManager.default.copyItem(atPath: source, toPath: staged.path)
                XCTAssertEqual(rename(staged.path, tool.path), 0, "errno \(errno)")
            }
            try put(each.first)
            let process = Process()
            process.executableURL = tool
            process.arguments = ["600"]
            try process.run()
            defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
            let pid = process.processIdentifier
            let path = try XCTUnwrap(ProcessTable.pidPath(pid))
            let seen = try XCTUnwrap(RunningCode.state(of: pid))
            XCTAssertEqual(seen.path, path)
            try put(each.then)
            process.terminate()
            waitForExit(process)

            let cache = SignatureCache()
            XCTAssertEqual(cache.signature(at: path)?.identifier, "com.apple.cat", "the file reads as what is there now")
            let reading = cache.reading(of: pid, at: path, lastSeen: seen)
            XCTAssertNil(reading.signature, "\(each.label): which is not what the process ran")
            XCTAssertTrue(reading.differsFromFile, each.label)
            XCTAssertEqual(cache.reading(of: pid, at: path).signature?.identifier, "com.apple.cat", "with nothing seen of the process, it reads as its file")
        }
    }

    /// The same reading keeps the signer of a program that has ended and whose file is the
    /// code it ran, run as any slice of the file.
    func testAProgramThatHasEndedReadsAsTheFileItRan() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "tattle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sleeps = "#include <unistd.h>\nint main(void) { sleep(600); return 0; }\n"
        let x86 = FileManager.default.isExecutableFile(atPath: "/usr/bin/arch") && (try? ran("/usr/bin/arch", ["-x86_64", "/usr/bin/true"])) == true
        let apples = folder.appending(path: "apples")
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: apples.path)
        var programs = [(apples, [String]()), (try built("adhoc", in: folder, source: sleeps), [])]
        if x86 {
            programs.append((try built("signed-universal", in: folder, source: sleeps, architectures: ["arm64", "x86_64"]), ["-x86_64"]))
            // As the compiler leaves it: the arm64 slice signed by the linker, the x86_64 one unsigned.
            programs.append((try built("bare-universal", in: folder, source: sleeps, architectures: ["arm64", "x86_64"], signed: false), ["-x86_64"]))
        }
        for (program, architecture) in programs {
            let label = "\(program.lastPathComponent) \(architecture.joined())"
            let process = Process()
            process.executableURL = architecture.isEmpty ? program : URL(fileURLWithPath: "/usr/bin/arch")
            process.arguments = architecture.isEmpty ? ["600"] : architecture + [program.path, "600"]
            try process.run()
            defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
            let pid = process.processIdentifier
            // arch replaces itself with the program, which takes a moment under translation.
            let deadline = Date().addingTimeInterval(30)
            while ProcessTable.pidPath(pid).map({ URL(fileURLWithPath: $0).lastPathComponent }) != program.lastPathComponent, Date() < deadline { usleep(20_000) }
            let path = try XCTUnwrap(ProcessTable.pidPath(pid), label)
            let seen = try XCTUnwrap(RunningCode.state(of: pid), label)
            XCTAssertEqual(seen.path, path, label)
            let cache = SignatureCache()
            let running = cache.reading(of: pid, at: path)
            XCTAssertNotNil(running.signature, label)
            process.terminate()
            waitForExit(process)

            let ended = cache.reading(of: pid, at: path, lastSeen: seen)
            XCTAssertEqual(ended.signature, running.signature, "\(label): as it read while it ran")
            XCTAssertFalse(ended.differsFromFile, label)
            XCTAssertEqual(SignatureCache().reading(of: pid, at: path, lastSeen: seen).signature, running.signature, "\(label): to a reader that never saw it run")
        }
    }

    private func ran(_ tool: String, _ arguments: [String]) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        return waitForExit(process) && process.terminationStatus == 0
    }

    /// The whole of it through Network: a program renames Apple's file over its own path,
    /// connects and exits before its signature is read. The observer reads what the kernel
    /// holds of the program's code with its line, while it runs.
    @MainActor
    func testNetworkDoesNotSignAnEndedProgramByAFileRenamedOverIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "tattle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Renames its first argument over its second, connects to the port in its third and
        // exits when the other end closes.
        let source = """
            #include <arpa/inet.h>
            #include <netinet/in.h>
            #include <stdio.h>
            #include <stdlib.h>
            #include <string.h>
            #include <sys/socket.h>
            #include <unistd.h>
            int main(int argc, char **argv) {
                if (argc != 4 || rename(argv[1], argv[2]) != 0) return 2;
                int fd = socket(AF_INET, SOCK_STREAM, 0);
                struct sockaddr_in address;
                memset(&address, 0, sizeof address);
                address.sin_family = AF_INET;
                address.sin_port = htons((unsigned short)atoi(argv[3]));
                address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
                if (connect(fd, (struct sockaddr *)&address, sizeof address) != 0) return 1;
                char byte;
                read(fd, &byte, 1);
                return 0;
            }

            """
        let tool = try built("tool", in: folder, source: source)
        let staged = folder.appending(path: "staged")
        try FileManager.default.copyItem(atPath: "/bin/cat", toPath: staged.path)

        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, size) } }, 0)
        XCTAssertEqual(Darwin.listen(listener, 4), 0)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(listener, $0, &size) } }
        let port = UInt16(bigEndian: address.sin_port)

        let process = Process()
        process.executableURL = tool
        process.arguments = [staged.path, tool.path, String(port)]
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        let pid = process.processIdentifier
        var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(Darwin.poll(&waiting, 1, 10_000), 1, "the program connected")
        let connection = Darwin.accept(listener, nil, nil)
        XCTAssertGreaterThanOrEqual(connection, 0)
        let path = try XCTUnwrap(ProcessTable.pidPath(pid))
        XCTAssertEqual(CodeSignature.read(path: path).identifier, "com.apple.cat", "Apple's file is at the program's path")

        // The program's end of the connection alone, as if both ends were on the local network.
        let sockets: @Sendable () throws -> [SocketEntry] = {
            try SocketTable.read().filter { $0.pid == pid && $0.remotePort == port }.map { entry in
                var entry = entry
                entry.localAddress = "10.99.0.2"
                entry.remoteAddress = "10.99.0.1"
                return entry
            }
        }
        let database = try AppDatabase.inMemory()
        let signatures = SignatureCache()
        let observer = NetworkObserver(
            store: ConnectionStore(database: database), rules: try RuleStore(database: database),
            settings: try AppSettings(store: SettingsStore(database: database)),
            socketTable: sockets, signature: { signatures.signature(at: $0) },
            executable: { process, path, seen in
                // The program exits between its line and the reading of its signature.
                if process == pid {
                    Darwin.close(connection)
                    let gone = Date().addingTimeInterval(10)
                    while RunningCode.state(of: pid) != nil, Date() < gone { usleep(1000) }
                }
                return signatures.reading(of: process, at: path, lastSeen: seen)
            })
        await observer.poll()
        waitForExit(process)
        XCTAssertNil(RunningCode.state(of: pid), "the program had ended when its signature was read")
        let owner = try XCTUnwrap(observer.snapshot?.connections.first { $0.connection.pid == pid }?.owner)
        XCTAssertEqual(owner.path, path)
        XCTAssertNil(owner.signature, "Apple did not sign what connected")
        XCTAssertNil(owner.identity)
    }

    func testTheKernelSaysWhatAProcessRuns() throws {
        let own = try XCTUnwrap(RunningCode.state(of: getpid()))
        XCTAssertEqual(own.path, ProcessTable.pidPath(getpid()))
        XCTAssertEqual(own.hash?.count, 20, "the test runner is signed")
        XCTAssertEqual(own.isUnsigned, false)
        XCTAssertEqual(RunningCode.state(of: getpid()), own, "the same at the next reading")
        XCTAssertTrue(RunningCode.matchesFile(getpid()))
        let launchd = try XCTUnwrap(RunningCode.state(of: 1), "another account's process")
        XCTAssertEqual(launchd.hash?.count, 20)
        XCTAssertFalse(launchd.isUnsigned)
        XCTAssertNotEqual(launchd.hash, own.hash)
        XCTAssertNil(RunningCode.state(of: Int32.max), "no such process")
        XCTAssertFalse(RunningCode.matchesFile(Int32.max))
    }

    /// The kernel lists a process that is exiting until it is a zombie, and by then answers
    /// for neither its file nor its code: read as a running process, it would be one that runs
    /// from no path. Whether a reading lands in that window is chance, so this ends several.
    func testAProcessOnItsWayOutReadsAsEnded() throws {
        for _ in 0..<20 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["600"]
            try process.run()
            let pid = process.processIdentifier
            XCTAssertNotNil(RunningCode.state(of: pid)?.status)
            kill(pid, SIGKILL)
            while let state = RunningCode.state(of: pid) {
                XCTAssertNotNil(state.status, "listed, and described by nothing: \(state)")
                XCTAssertNotNil(state.hash, "listed, with a status and no hash for its signed code: \(state)")
            }
            process.waitUntilExit()
        }
    }

    // MARK: - When the check is made

    /// A machine with one program on it, a publisher's unless a test says otherwise, and the
    /// processes that run it.
    private final class Machine: @unchecked Sendable {
        let file = FileManager.default.temporaryDirectory.appending(path: "tattle-" + UUID().uuidString)
        var signature = CodeSignature(signer: .developerID(name: "EXAMPLE DEVELOPER"), identifier: "tool", teamIdentifier: "EXAMPLE123")
        lazy var code: RunningCode.State? = RunningCode.State(path: file.path, hash: Data([1]), status: RunningCode.signedStatus | 1)
        var ended = Set<Int32>()
        var matches = true
        /// Whether the file holds the code of a hash that is not its signature's, in another slice.
        var holdsCode = true
        var checks = 0
        var duringCheck: (() -> Void)?

        lazy var cache = SignatureCache(
            files: { _ in [] }, read: { [unowned self] _ in CodeSignature.Reading(signature: signature) },
            running: { [unowned self] pid in ended.contains(pid) ? nil : code },
            matchesFile: { [unowned self] _ in
                checks += 1
                duringCheck?()
                return matches
            },
            holds: { [unowned self] _, _ in holdsCode })

        init() throws { try install("one") }
        deinit { try? FileManager.default.removeItem(at: file) }

        /// Puts another file at the program's path, as a rename over it does.
        func install(_ content: String) throws { try Data(content.utf8).write(to: file, options: .atomic) }

        func signer(of pid: Int32) -> CodeSignature? { cache.signature(of: pid, at: file.path) }
    }

    func testACheckIsMadeOncePerCodeAndFile() throws {
        let machine = try Machine()
        XCTAssertEqual(machine.signer(of: 7), machine.signature)
        XCTAssertEqual(machine.signer(of: 7), machine.signature)
        XCTAssertEqual(machine.checks, 1, "the same code and the same file")

        try machine.install("two")
        XCTAssertEqual(machine.signer(of: 7), machine.signature)
        XCTAssertEqual(machine.checks, 2, "another file at the path, under the same process")

        machine.code?.hash = Data([2])
        XCTAssertEqual(machine.signer(of: 7), machine.signature)
        XCTAssertEqual(machine.checks, 3, "the process started another program, or its pid went to another process")

        machine.code?.status = RunningCode.signedStatus
        XCTAssertEqual(machine.signer(of: 7), machine.signature)
        XCTAssertEqual(machine.checks, 4, "the kernel changed what it says of the code")

        XCTAssertEqual(machine.signer(of: 8), machine.signature)
        XCTAssertEqual(machine.checks, 5, "another process, running the same code")

        machine.matches = false
        try machine.install("three")
        XCTAssertNil(machine.signer(of: 7))
        XCTAssertNil(machine.signer(of: 7))
        XCTAssertEqual(machine.checks, 6, "a failure is kept as a success is")
        XCTAssertEqual(machine.cache.signature(at: machine.file.path), machine.signature, "the file still reads as its signer's")
    }

    func testWithoutTheKernelsWordEveryReadingChecks() throws {
        let machine = try Machine()
        machine.code = RunningCode.State(path: machine.file.path)
        XCTAssertEqual(machine.signer(of: 7), machine.signature)
        machine.matches = false
        XCTAssertNil(machine.signer(of: 7), "nothing says the code is the code last checked")
        XCTAssertEqual(machine.checks, 2)

        machine.code = RunningCode.State(path: machine.file.path, status: RunningCode.signedStatus | 1)
        machine.matches = true
        XCTAssertEqual(machine.signer(of: 7), machine.signature, "signed code whose hash the kernel did not give")
        XCTAssertEqual(machine.signer(of: 7), machine.signature)
        XCTAssertEqual(machine.checks, 4)
    }

    func testUnsignedRunningCodeIsNotASignedFileWithoutACheck() throws {
        let machine = try Machine()
        machine.code = RunningCode.State(path: machine.file.path, status: 1)
        XCTAssertNil(machine.signer(of: 7), "the kernel holds no signature for what runs")
        XCTAssertNil(machine.signer(of: 7))
        XCTAssertEqual(machine.checks, 0)
    }

    func testACheckThatSpansAChangeDoesNotVouch() throws {
        let machine = try Machine()
        func unsettled() -> Bool {
            let reading = machine.cache.reading(of: 7, at: machine.file.path)
            XCTAssertNil(reading.signature)
            return !reading.isSettled
        }
        machine.duringCheck = { machine.code?.hash = Data([2]) }
        XCTAssertTrue(unsettled(), "the process started another program while it was checked")
        machine.duringCheck = { try? machine.install("two") }
        XCTAssertTrue(unsettled(), "another file arrived at the path while it was checked")
        machine.duringCheck = nil
        XCTAssertEqual(machine.signer(of: 7), machine.signature, "neither was kept")
        XCTAssertEqual(machine.checks, 3)

        machine.code?.path = "/x/another"
        XCTAssertTrue(unsettled(), "the process now runs from another path than the one it was listed at")
        XCTAssertEqual(machine.checks, 3)

        machine.code?.path = machine.file.path
        machine.matches = false
        try machine.install("three")
        let differs = machine.cache.reading(of: 7, at: machine.file.path)
        XCTAssertNil(differs.signature)
        XCTAssertTrue(differs.isSettled, "a file that is not the running code is an answer, and is kept")
    }

    /// A process with no signer because its file is not the code it runs is told from one whose
    /// file was not checked, or whose check said nothing.
    func testAReadingSaysWhenItsFileIsNotTheRunningCode() throws {
        let machine = try Machine()
        func differs(_ pid: Int32) -> Bool { machine.cache.reading(of: pid, at: machine.file.path).differsFromFile }
        XCTAssertFalse(differs(7), "the file is the code it runs")
        machine.matches = false
        try machine.install("two")
        XCTAssertTrue(differs(7))
        XCTAssertTrue(differs(7), "and from the verdict kept")
        machine.duringCheck = { try? machine.install("three") }
        XCTAssertFalse(differs(8), "a check that spanned a change")
        machine.duringCheck = nil
        machine.ended = [9]
        XCTAssertFalse(differs(9), "a process that has ended reads as its file")
        machine.code?.status = RunningCode.signedStatus
        XCTAssertNil(machine.signer(of: 11))
        XCTAssertFalse(differs(11), "code changed in memory, whatever the file holds")
        machine.code?.status = 1
        XCTAssertTrue(differs(10), "unsigned code under a file that names a signer")
        machine.signature = CodeSignature(signer: .adHoc)
        try machine.install("four")
        XCTAssertFalse(differs(10), "a file that names no signer is not checked")
    }

    /// A file read while it was being replaced may read as neither the old nor the new: what
    /// keeps a process's reading is told, whether or not the process was checked against it.
    func testAFileThatChangedWhileItWasReadIsNotASettledReading() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "tattle-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("one".utf8).write(to: file)
        final class Read: @unchecked Sendable {
            var signature = CodeSignature(signer: .invalid)
            var changesFile = true
        }
        let read = Read()
        let ended = Read()
        let cache = SignatureCache(
            files: { _ in [] },
            read: { path in
                if read.changesFile { try? Data("another".utf8).write(to: URL(fileURLWithPath: path), options: .atomic) }
                return CodeSignature.Reading(signature: read.signature)
            },
            running: { _ in ended.changesFile ? RunningCode.State(path: file.path, hash: Data([1]), status: 0x2000_0001) : nil },
            matchesFile: { _ in true })

        var reading = cache.reading(of: 7, at: file.path)
        XCTAssertEqual(reading.signature?.signer, .invalid, "shown, as a file's reading is")
        XCTAssertFalse(reading.isSettled, "a signature no one is checked against")

        read.signature = CodeSignature(signer: .developerID(name: "EXAMPLE DEVELOPER"), teamIdentifier: "EXAMPLE123")
        reading = cache.reading(of: 7, at: file.path)
        XCTAssertNil(reading.signature, "a signer is not shown from a reading that was not settled")
        XCTAssertFalse(reading.isSettled)

        ended.changesFile = false
        reading = cache.reading(of: 7, at: file.path)
        XCTAssertEqual(reading.signature, read.signature, "a process that has ended reads as its file")
        XCTAssertFalse(reading.isSettled)

        read.changesFile = false
        XCTAssertTrue(cache.reading(of: 7, at: file.path).isSettled)
    }

    func testAProcessThatHasEndedReadsAsItsFile() throws {
        let machine = try Machine()
        machine.matches = false
        machine.ended = [7]
        XCTAssertEqual(machine.signer(of: 7), machine.signature)
        XCTAssertEqual(machine.checks, 0)
        machine.ended = []
        machine.duringCheck = { machine.ended = [7] }
        XCTAssertEqual(machine.signer(of: 7), machine.signature, "ended while it was checked")
        machine.ended = []
        machine.holdsCode = false
        XCTAssertNil(machine.signer(of: 7), "ended while it was checked, having run code the file does not hold")
    }

    /// What the kernel held of a process's code while it ran says, once it has ended, whether
    /// the file at its path is what it ran.
    func testAProcessThatHasEndedIsReadByWhatWasSeenOfIt() throws {
        let machine = try Machine()
        machine.ended = [7]
        let path = machine.file.path
        let valid = RunningCode.signedStatus | RunningCode.validStatus
        func reading(_ seen: RunningCode.State?) -> SignatureCache.ProcessReading { machine.cache.reading(of: 7, at: path, lastSeen: seen) }
        let ran = RunningCode.State(path: path, hash: Data([1]), status: valid)

        XCTAssertEqual(reading(ran).signature, machine.signature, "code the file holds in one of its slices")
        XCTAssertEqual(reading(nil).signature, machine.signature, "nothing seen of it")
        XCTAssertEqual(reading(RunningCode.State(path: "/elsewhere", hash: Data([1]), status: valid)).signature, machine.signature, "seen running another program")
        XCTAssertEqual(reading(RunningCode.State(path: path)).signature, machine.signature, "seen, and the kernel described none of its code")
        XCTAssertEqual(reading(RunningCode.State(path: path, status: valid)).signature, machine.signature, "signed code the kernel gave no hash for")
        let unsigned = reading(RunningCode.State(path: path, status: 0))
        XCTAssertNil(unsigned.signature, "unsigned code is not a publisher's file")
        XCTAssertTrue(unsigned.differsFromFile)
        let altered = reading(RunningCode.State(path: path, hash: Data([1]), status: RunningCode.signedStatus))
        XCTAssertNil(altered.signature, "code the kernel no longer held as it was signed")
        XCTAssertFalse(altered.differsFromFile)
        machine.holdsCode = false
        let other = reading(ran)
        XCTAssertNil(other.signature, "code the file holds in none of its slices")
        XCTAssertTrue(other.differsFromFile)
        XCTAssertTrue(other.isSettled)
        XCTAssertEqual(machine.checks, 0, "nothing runs to check")

        // A file that names no signer has its code's hash to tell it by.
        machine.signature = CodeSignature(signer: .adHoc, codeHash: "01")
        try machine.install("ad hoc")
        XCTAssertEqual(reading(ran).signature, machine.signature, "the hash the file carries")
        XCTAssertEqual(reading(RunningCode.State(path: path, status: 0)).signature, machine.signature, "its unsigned slice")
        XCTAssertNil(reading(RunningCode.State(path: path, hash: Data([2]), status: valid)).signature, "another hash, in none of its slices")
        machine.holdsCode = true
        XCTAssertEqual(reading(RunningCode.State(path: path, hash: Data([2]), status: valid)).signature, machine.signature, "another slice's hash")
    }

    func testOnlyAFileThatNamesASignerOrCarriesACodeHashOutsideMacOSIsChecked() throws {
        let machine = try Machine()
        machine.matches = false
        for signer in [CodeSignature.Signer.adHoc, .unsigned, .invalid, .notIssuedByApple] {
            machine.signature = CodeSignature(signer: signer)
            try machine.install("\(signer)")
            XCTAssertEqual(machine.signer(of: 7)?.signer, signer)
        }
        XCTAssertEqual(machine.checks, 0, "none of them names a signer or carries a code hash for the process to borrow")

        let apple = CodeSignature(signer: .apple, identifier: "com.apple.tool")
        let installed = SignatureCache(
            files: { _ in [] }, read: { _ in CodeSignature.Reading(signature: apple) },
            running: { _ in RunningCode.State(path: "/usr/libexec/tool", hash: Data([1]), status: 1) },
            matchesFile: { _ in XCTFail("only macOS can put a file there"); return false })
        XCTAssertEqual(installed.signature(of: 7, at: "/usr/libexec/tool"), apple)

        machine.signature = apple
        try machine.install("a copy of Apple's")
        XCTAssertNil(machine.signer(of: 7), "Apple's signature on a file anyone can replace")
        XCTAssertEqual(machine.checks, 1)
    }

    /// A file that names no signer still says which code it is, by its code's hash, and an
    /// answer is kept for it under that hash: the process is that code only when the kernel
    /// holds the same hash for it, or the check says it runs another slice of the file.
    func testAFileThatNamesNoSignerIsTheProcessesCodeByItsHash() throws {
        let machine = try Machine()
        machine.matches = false
        machine.signature = CodeSignature(signer: .adHoc, identifier: "tool", codeHash: "01")
        try machine.install("its own")
        XCTAssertEqual(machine.signer(of: 7), machine.signature, "the kernel's hash is the file's")
        XCTAssertEqual(machine.checks, 0, "which needs no check")

        let other = CodeSignature(signer: .adHoc, identifier: "other", codeHash: "02")
        machine.signature = other
        try machine.install("another")
        XCTAssertNil(machine.signer(of: 7), "another ad hoc file renamed over the path")
        XCTAssertNil(CodeIdentity.of(machine.signer(of: 7), path: machine.file.path), "whose kept answer is not the process's")
        XCTAssertTrue(machine.cache.reading(of: 7, at: machine.file.path).differsFromFile)
        XCTAssertEqual(machine.checks, 1, "checked once for the code and the file")

        machine.matches = true
        try machine.install("universal")
        XCTAssertEqual(machine.signer(of: 7), other, "the process runs another slice of the file")
        XCTAssertEqual(machine.checks, 2)

        machine.matches = false
        machine.code = RunningCode.State(path: machine.file.path, status: RunningCode.signedStatus | 1)
        XCTAssertEqual(machine.signer(of: 7), other, "without the kernel's hash nothing says otherwise")
        XCTAssertEqual(machine.checks, 2)
        machine.code = RunningCode.State(path: machine.file.path, status: 1)
        XCTAssertEqual(machine.signer(of: 7), other, "nor does unsigned code, for which the kernel holds no hash")
        XCTAssertFalse(machine.cache.reading(of: 7, at: machine.file.path).differsFromFile)
        XCTAssertEqual(machine.checks, 2)
        machine.ended = [7]
        XCTAssertEqual(machine.signer(of: 7), other, "a process that has ended reads as its file")
        XCTAssertEqual(machine.checks, 2)
    }

    func testVerdictsOfProcessesThatEndedAreDropped() throws {
        let machine = try Machine()
        let first: ClosedRange<Int32> = 1...1024
        for pid in first { _ = machine.signer(of: pid) }
        XCTAssertEqual(machine.checks, 1024)
        machine.ended = Set(first.dropLast())
        _ = machine.signer(of: 5000)
        machine.ended = []
        machine.checks = 0
        _ = machine.signer(of: 1024)
        _ = machine.signer(of: 5000)
        XCTAssertEqual(machine.checks, 0, "the processes still running are kept")
        _ = machine.signer(of: 1)
        XCTAssertEqual(machine.checks, 1, "a pid that came back is checked as new")
    }

    // MARK: - What the tabs show

    private let slack = CodeSignature(signer: .developerID(name: "Slack Technologies"), identifier: "com.tinyspeck.slackmacgap", teamIdentifier: "BQR82RBBHL")
    private let helper = CodeSignature(signer: .developerID(name: "Slack Technologies"), identifier: "com.tinyspeck.slackmacgap.helper", teamIdentifier: "BQR82RBBHL")
    private let agent = CodeSignature(signer: .developerID(name: "EXAMPLE DEVELOPER"), identifier: "agent", teamIdentifier: "EXAMPLE123")
    private let python = CodeSignature(signer: .developerID(name: "Python Software Foundation"), identifier: "org.python.python", teamIdentifier: "PYTHON1234")
    private let app = "/Applications/Slack.app"

    private var signatures: [String: CodeSignature] {
        [app: slack, "\(app)/Contents/MacOS/Slack": slack, "\(app)/Contents/Frameworks/Helper": helper,
         "/opt/agent/agent": agent, "/opt/python/bin/python3": python]
    }

    /// As the table lists them: named without their signatures.
    private var processes: [Int32: ProcessEntry] {
        func entry(_ pid: Int32, _ parent: Int32, _ path: String, arguments: [String]? = nil) -> ProcessEntry {
            ProcessEntry(pid: pid, parentPid: parent, uid: 501, name: URL(fileURLWithPath: path).lastPathComponent, path: path,
                         arguments: arguments, started: .distantPast)
        }
        let list = [
            entry(100, 1, "\(app)/Contents/MacOS/Slack"), entry(101, 100, "\(app)/Contents/Frameworks/Helper"),
            entry(300, 1, "/opt/agent/agent"), entry(400, 1, "/opt/python/bin/python3", arguments: ["python3", "/opt/job.py"]),
        ]
        return Dictionary(list.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// The app's own process, the agent and the interpreter run code that is not their file's;
    /// the app's helper runs its own.
    private func executable(_ pid: Int32, _ path: String) -> CodeSignature? {
        [100, 300, 400].contains(pid) ? nil : signatures[path]
    }

    private func reading(_ pid: Int32, _ path: String) -> SignatureCache.ProcessReading {
        [100, 300, 400].contains(pid) ? SignatureCache.ProcessReading(differsFromFile: true) : SignatureCache.ProcessReading(signature: signatures[path])
    }

    private func value(_ name: String, in facts: [Fact]) -> String? { facts.first { $0.name == name }?.value }

    func testProcessesShowNoSignerForAProcessItsFileDoesNotVouchFor() throws {
        let entries = processes.values.map { $0.named(signature: $0.executableSignature(executable)).read(reading) }.sorted { $0.pid < $1.pid }
        let snapshot = ProcessSnapshot.build(
            entries: entries, previous: nil, bundleSignature: { self.signatures[$0] },
            mainExecutable: { _ in "\(self.app)/Contents/MacOS/Slack" }, responsible: { _ in nil })

        for pid: Int32 in [100, 300] {
            let item = try XCTUnwrap(snapshot.item(pid: pid))
            XCTAssertNil(item.signature, "pid \(pid)")
            XCTAssertNil(item.identity, "pid \(pid)")
            XCTAssertEqual(item.signerText, "changed on disk since it started", "pid \(pid)")
            XCTAssertNil(value("Signed by", in: item.facts), "pid \(pid)")
            XCTAssertNil(value("Team", in: item.facts), "pid \(pid)")
        }
        XCTAssertEqual(snapshot.item(pid: 101)?.signature, helper, "a process that runs its file keeps its signer")
        XCTAssertEqual(snapshot.item(pid: 101)?.identity?.text, "team:BQR82RBBHL:com.tinyspeck.slackmacgap.helper")

        let row = try XCTUnwrap(snapshot.group(id: app))
        XCTAssertEqual(row.leaderPid, 100)
        XCTAssertNil(row.signature, "the app's row does not name the signer while its own process runs other code")
        XCTAssertNil(row.identity)
        XCTAssertNil(value("Signed by", in: row.facts))
        XCTAssertEqual(row.signerText, "changed on disk since it started", "an app updated in place")
        let alone = try XCTUnwrap(snapshot.group(id: "pid:300"))
        XCTAssertNil(alone.signature)
        XCTAssertNil(alone.identity)
        XCTAssertEqual(alone.signerText, "changed on disk since it started")

        let script = try XCTUnwrap(snapshot.item(pid: 400))
        XCTAssertEqual(script.signature?.signer, .script, "what the command line says, as for any file of an interpreter's name")
        XCTAssertNil(script.interpreterSignature, "and no signer for the interpreter")
        XCTAssertNil(value("Interpreter signed by", in: script.facts))
        XCTAssertEqual(script.signerText, "python3 script", "the row says what runs, the script")
    }

    /// No signer for another reason reads as it did: a signature not read, a reading that did
    /// not settle, and an app's row while a file in its bundle is one its signer did not sign.
    func testProcessesSayNothingOfAFileThatWasNotFoundToDiffer() throws {
        let other = CodeSignature(signer: .developerID(name: "EXAMPLE DEVELOPER"), identifier: "other", teamIdentifier: "EXAMPLE123")
        for unread in [SignatureCache.ProcessReading(), SignatureCache.ProcessReading(isSettled: false)] {
            let entries = processes.values.map {
                $0.read { pid, path in
                    switch pid {
                    case 101: SignatureCache.ProcessReading(signature: other)
                    case 300: unread
                    default: SignatureCache.ProcessReading(signature: self.signatures[path])
                    }
                }
            }
            let snapshot = ProcessSnapshot.build(
                entries: entries.sorted { $0.pid < $1.pid }, previous: nil, bundleSignature: { self.signatures[$0] },
                mainExecutable: { _ in "\(self.app)/Contents/MacOS/Slack" }, responsible: { _ in nil })
            XCTAssertNil(snapshot.item(pid: 300)?.signerText, "\(unread)")
            XCTAssertNil(snapshot.group(id: "pid:300")?.signerText, "\(unread)")
            XCTAssertEqual(snapshot.item(pid: 101)?.signerText, "EXAMPLE DEVELOPER")
            let row = try XCTUnwrap(snapshot.group(id: app))
            XCTAssertNil(row.signature, "a file in the bundle its signer did not sign")
            XCTAssertNil(row.signerText)
        }

        let entries = processes.values.map { $0.read { pid, path in pid == 101 ? SignatureCache.ProcessReading(signature: other) : self.reading(pid, path) } }
        let both = ProcessSnapshot.build(
            entries: entries.sorted { $0.pid < $1.pid }, previous: nil, bundleSignature: { self.signatures[$0] },
            mainExecutable: { _ in "\(self.app)/Contents/MacOS/Slack" }, responsible: { _ in nil })
        XCTAssertEqual(both.item(pid: 100)?.signerText, "changed on disk since it started")
        XCTAssertNil(both.group(id: app)?.signerText, "the app updated in place, with a file its signer did not sign beside it")
    }

    func testNetworkShowsNoSignerForAProcessItsFileDoesNotVouchFor() {
        func owner(_ pid: Int32) -> ConnectionOwner {
            ConnectionOwner.resolve(pid: pid, in: processes, runningApp: { _ in nil }, responsible: { _ in nil },
                                    executable: executable, signature: { self.signatures[$0] })
        }
        func live(_ pid: Int32) -> LiveConnection {
            let connection = Connection(
                id: "\(pid):tcp/50000>1.1.1.1:443", proto: .tcp, pid: pid, uid: 501, localPort: 50000, remoteAddress: "1.1.1.1", remotePort: 443,
                isIPv6: false, scope: .remote, tcpState: 4, firstSeen: .distantPast, lastSeen: .distantPast, ended: nil, preExisting: false,
                direction: .outbound)
            return LiveConnection(connection: connection, owner: owner(pid), isNew: false)
        }

        let own = owner(100)
        XCTAssertNil(own.signature)
        XCTAssertNil(own.identity)
        XCTAssertTrue(own.isForeignToApp)
        XCTAssertNil(own.groupSignature)
        XCTAssertNil(own.groupIdentity)
        XCTAssertNil(value("Signed by", in: live(100).facts(now: .distantPast)))
        XCTAssertEqual(owner(101).groupSignature, slack, "the helper alone reads as the app's")

        let rows = NetworkSnapshot(connections: [live(100), live(101), live(300)], takenAt: .distantPast).groups
        let row = rows.first { $0.id == app }
        XCTAssertEqual(row?.connections.count, 2)
        XCTAssertNil(row?.signature, "the app's row, with a connection of the process that runs other code")
        XCTAssertNil(row?.identity)
        let alone = rows.first { $0.id == "process:agent" }
        XCTAssertNil(alone?.signature)
        XCTAssertNil(alone?.identity)

        let script = owner(400)
        XCTAssertEqual(script.signature?.signer, .script)
        XCTAssertNil(script.interpreterSignature)
    }

    /// A file read as Apple's shell the first time and as a publisher's program from then on, as
    /// one that changes between two readings is.
    private final class ChangingFile: @unchecked Sendable {
        static let shell = CodeSignature(signer: .apple, identifier: "com.apple.zsh")
        static let program = CodeSignature(signer: .developerID(name: "EXAMPLE DEVELOPER"), identifier: "agent", teamIdentifier: "EXAMPLE123")
        private let lock = NSLock()
        private var count = 0
        var reads: Int { lock.withLock { count } }
        func signature() -> CodeSignature {
            lock.withLock {
                count += 1
                return count == 1 ? Self.shell : Self.program
            }
        }
    }

    /// What a process is named after and who signed it come from one reading of its file.
    func testProcessesNameAndSignAProcessByOneReading() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        defer { process.terminate() }
        let pid = process.processIdentifier
        let file = ChangingFile()
        let entries = try ProcessTable.read(fallback: { _ in [:] }, reading: { process, _ in
            process == pid ? SignatureCache.ProcessReading(signature: file.signature()) : nil
        })
        let snapshot = ProcessSnapshot.build(entries: entries, previous: nil, bundleSignature: { _ in nil })
        let item = try XCTUnwrap(snapshot.item(pid: pid))
        XCTAssertNotNil(item.interpreter, "named as the shell it was first read as")
        XCTAssertEqual(item.interpreterSignature, ChangingFile.shell, "and signed as that shell")
        XCTAssertEqual(file.reads, 1)
    }

    func testNetworkNamesAndSignsAnOwnerByOneReading() {
        let entry = ProcessEntry(pid: 500, parentPid: 1, uid: 501, name: "agent", path: "/bin/agent", arguments: ["agent", "/opt/job.sh"], started: .distantPast)
        let file = ChangingFile()
        let owner = ConnectionOwner.resolve(pid: 500, in: [500: entry], runningApp: { _ in nil }, responsible: { _ in nil },
                                            executable: { _, _ in file.signature() }, signature: { _ in nil })
        XCTAssertEqual(owner.processName, "job.sh", "named as the shell's script")
        XCTAssertEqual(owner.interpreterSignature?.identifier, ChangingFile.shell.identifier, "and signed as that shell")
        XCTAssertEqual(file.reads, 1)
    }

    /// A process table of one agent, a socket table the test fills, and readings of the agent
    /// that are settled or not as the test says.
    private final class Network: @unchecked Sendable {
        static let pid: Int32 = 9_000_100
        static let signed = CodeSignature(signer: .developerID(name: "EXAMPLE DEVELOPER"), identifier: "agent", teamIdentifier: "EXAMPLE123")
        private let lock = NSLock()
        private var sockets: [SocketEntry] = []
        private var settled = false
        private var running = true
        private var read = 0

        var isSettled: Bool {
            get { lock.withLock { settled } }
            set { lock.withLock { settled = newValue } }
        }
        var isRunning: Bool {
            get { lock.withLock { running } }
            set { lock.withLock { running = newValue } }
        }
        /// How many times the agent's signature was read.
        var readings: Int { lock.withLock { read } }

        func open(_ port: UInt16) {
            let socket = SocketEntry(
                proto: .tcp, isIPv6: false, localAddress: "192.168.1.5", localPort: port, remoteAddress: "17.1.1.1", remotePort: 443,
                tcpState: SocketEntry.tcpEstablished, pid: Self.pid, effectivePid: 0, uid: 501)
            lock.withLock { sockets.append(socket) }
        }

        @MainActor
        func observer() throws -> NetworkObserver {
            let database = try AppDatabase.inMemory()
            let agent = ProcessEntry(pid: Self.pid, parentPid: 1, uid: 501, name: "agent", path: "/opt/agent/agent", started: .distantPast)
            return NetworkObserver(
                store: ConnectionStore(database: database), rules: try RuleStore(database: database),
                settings: try AppSettings(store: SettingsStore(database: database)),
                socketTable: { self.lock.withLock { self.sockets } },
                processRecords: {
                    let records = self.isRunning ? [Self.pid: agent] : [:]
                    return ProcessRecords { pids in
                        ProcessTable.lines(of: pids, in: records, parent: \.parentPid, entry: { $0 }, responsible: { _ in nil })
                    }
                },
                signature: { _ in nil },
                executable: { _, _, _ in
                    self.lock.withLock {
                        self.read += 1
                        return self.settled ? SignatureCache.ProcessReading(signature: Self.signed) : SignatureCache.ProcessReading(isSettled: false)
                    }
                })
        }
    }

    @MainActor
    private func owner(_ port: UInt16, in observer: NetworkObserver) -> ConnectionOwner? {
        observer.snapshot?.connections.first { $0.connection.localPort == port }?.owner
    }

    /// Network keeps an owner for as long as its process has a connection open. One read
    /// while its file or its process was changing has no signer, and would have none for
    /// every connection after.
    @MainActor
    func testNetworkReadsAnOwnerAgainWhenItsReadingWasNotSettled() async throws {
        let network = Network()
        let observer = try network.observer()

        network.open(40000)
        await observer.poll()
        XCTAssertEqual(observer.snapshot?.connections.count, 1)
        XCTAssertNil(owner(40000, in: observer)?.signature, "nothing said whether the file was the running code")

        network.isSettled = true
        network.open(40001)
        await observer.poll()
        XCTAssertEqual(owner(40001, in: observer)?.signature, Network.signed, "the owner is read again for the next connection")
        XCTAssertNil(owner(40000, in: observer)?.signature, "the first keeps the owner it opened with")

        network.isSettled = false
        let readings = network.readings
        network.open(40002)
        await observer.poll()
        XCTAssertEqual(owner(40002, in: observer)?.signature, Network.signed, "a settled owner is kept")
        XCTAssertEqual(network.readings, readings, "and not read again")
    }

    /// A file that keeps changing never settles, and each reading of an owner reads its file.
    @MainActor
    func testNetworkStopsReadingAnOwnerThatNeverSettles() async throws {
        let network = Network()
        let observer = try network.observer()
        var readings: [Int] = []
        for port: UInt16 in 40000..<40008 {
            network.open(port)
            await observer.poll()
            readings.append(network.readings)
        }
        let each = readings[0]
        XCTAssertGreaterThan(each, 0)
        XCTAssertEqual(readings, [1, 2, 3, 4, 4, 4, 4, 4].map { $0 * each }, "once, then \(NetworkObserver.ownerReadings) times more")
        XCTAssertEqual(owner(40007, in: observer)?.processName, "agent", "the owner is kept as it was last read")
        XCTAssertNil(owner(40007, in: observer)?.signature)
    }

    /// What is known of an owner is better than nothing: one waiting to be read again is not
    /// dropped for a process that is gone by then.
    @MainActor
    func testNetworkKeepsAnUnsettledOwnerWhoseProcessHasEnded() async throws {
        let network = Network()
        let observer = try network.observer()
        network.open(40000)
        await observer.poll()
        XCTAssertEqual(owner(40000, in: observer)?.processName, "agent")

        network.isRunning = false
        network.open(40001)
        await observer.poll()
        XCTAssertEqual(owner(40001, in: observer)?.processName, "agent", "not a row of its own named for the pid")
        XCTAssertEqual(owner(40001, in: observer)?.groupID, owner(40000, in: observer)?.groupID)
    }

    func testPortsShowNoSignerForAProcessItsFileDoesNotVouchFor() throws {
        func listener(_ pid: Int32, _ port: UInt16) -> SocketEntry {
            SocketEntry(proto: .tcp, isIPv6: false, localAddress: "0.0.0.0", localPort: port, remoteAddress: "0.0.0.0", remotePort: 0,
                        tcpState: SocketEntry.tcpListen, pid: pid, effectivePid: 0, uid: 501)
        }
        let snapshot = PortsSnapshot.build(
            entries: [listener(300, 8000), listener(101, 8001), listener(400, 8002)], services: .empty,
            processes: { self.processes[$0] }, executable: executable)
        let item = try XCTUnwrap(snapshot.items.first { $0.pid == 300 })
        XCTAssertNil(item.signature)
        XCTAssertNil(item.identity)
        XCTAssertNil(value("Signed by", in: item.facts))
        XCTAssertEqual(snapshot.items.first { $0.pid == 101 }?.signature, helper)
        let script = try XCTUnwrap(snapshot.items.first { $0.pid == 400 })
        XCTAssertEqual(script.signature?.signer, .script)
        XCTAssertNil(script.interpreterSignature)
    }
}
