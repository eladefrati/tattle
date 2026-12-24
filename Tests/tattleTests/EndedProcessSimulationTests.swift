import Darwin
import Foundation
import XCTest
@testable import tattle

/// What a reading of a process that has ended is judged by (`SignatureCache.reading(of:at:lastSeen:)`):
/// real programs on this Mac that exit at once must keep their signer, and a program that
/// renames a signed file over its own path, connects and exits must not get that file's.
/// Each test runs only when its environment variable is set, and prints its counts.
final class EndedProcessSimulationTests: XCTestCase {
    /// Starts each program listed in the file `TATTLE_SIM_PROGRAMS` names, one command line a
    /// line, and reads it as the Network tab does: what the kernel holds of its code and its
    /// path while it runs, its signature once it has exited. A program still running after
    /// 3 s is killed. With `TATTLE_SIM_X86` set, each universal program is also run as x86_64.
    /// Fails if any program reads with another signature than its file's, which is how it
    /// read before what was seen of it counted.
    func testShortLivedProgramsKeepTheirSigner() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let list = environment["TATTLE_SIM_PROGRAMS"] else { throw XCTSkip("set TATTLE_SIM_PROGRAMS to a file of command lines") }
        let lines = try String(contentsOfFile: list, encoding: .utf8).split(separator: "\n").map { $0.split(separator: " ").map(String.init) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "tattle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = SignatureCache()
        var counts: [String: (runs: Int, checked: Int, seenHash: Int, seenUnsigned: Int, unseen: Int, gone: Int, lost: Int)] = [:]
        var lost: [String] = [], killed = 0, failed = 0
        let began = Date()

        func run(_ command: [String], as label: String) {
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            for descriptor: Int32 in [0, 1, 2] { posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", descriptor == 0 ? O_RDONLY : O_WRONLY, 0) }
            posix_spawn_file_actions_addchdir(&actions, folder.path)
            let argv = command.map { strdup($0) } + [nil]
            defer { argv.forEach { free($0) } }
            var pid: pid_t = 0
            guard posix_spawn(&pid, command[0], &actions, nil, argv, environ) == 0 else {
                failed += 1
                return
            }
            // The code before the path, as the observer reads them. `arch` replaces itself
            // with the program, so one started through it is read once it has.
            var seen = RunningCode.state(of: pid)
            var path = ProcessTable.pidPath(pid)
            let replaced = Date().addingTimeInterval(2)
            while command[0] == "/usr/bin/arch", path == "/usr/bin/arch", Date() < replaced {
                usleep(200)
                seen = RunningCode.state(of: pid)
                path = ProcessTable.pidPath(pid)
            }
            var status: Int32 = 0
            let limit = Date().addingTimeInterval(3)
            while waitpid(pid, &status, WNOHANG) == 0 {
                if Date() > limit {
                    kill(pid, SIGKILL)
                    waitpid(pid, &status, 0)
                    killed += 1
                    break
                }
                usleep(500)
            }
            guard let path, path != "/usr/bin/arch" else {
                counts[label + " | exited before its path was read", default: (0, 0, 0, 0, 0, 0, 0)].gone += 1
                return
            }
            let file = cache.reading(of: pid, at: path)
            let read = cache.reading(of: pid, at: path, lastSeen: seen)
            let isChecked = !ApplesProgram.isInstalled(at: path) && (file.signature?.namesSigner == true || file.signature?.codeHash != nil)
            let key = "\(label) | \(file.signature?.located(at: path).summary ?? "no signature")"
            counts[key, default: (0, 0, 0, 0, 0, 0, 0)].runs += 1
            if isChecked { counts[key]?.checked += 1 }
            if seen?.path == path, seen?.hash != nil {
                counts[key]?.seenHash += 1
            } else if seen?.path == path, seen?.isUnsigned == true {
                counts[key]?.seenUnsigned += 1
            } else {
                counts[key]?.unseen += 1
            }
            if read.signature != file.signature {
                counts[key]?.lost += 1
                lost.append("\(command.joined(separator: " ")): \(path), file \(String(describing: file.signature)), seen \(String(describing: seen))")
            }
        }

        for (index, command) in lines.enumerated() where !command.isEmpty {
            run(command, as: "as started")
            if environment["TATTLE_SIM_X86"] != nil { run(["/usr/bin/arch", "-x86_64"] + command, as: "as x86_64") }
            if index % 50 == 49 { print(String(format: "SIM programs: %d of %d after %.0f s", index + 1, lines.count, Date().timeIntervalSince(began))) }
        }
        for (key, count) in counts.sorted(by: { $0.key < $1.key }) {
            print("SIM programs \(key): runs \(count.runs + count.gone), checked against what was seen \(count.checked), seen with a hash \(count.seenHash), seen unsigned \(count.seenUnsigned), not seen at that path \(count.unseen), lost their signer \(count.lost)")
        }
        print("SIM programs: \(lines.count) command lines, \(killed) killed after 3 s, \(failed) not started")
        lost.forEach { print("SIM programs LOST \($0)") }
        XCTAssertEqual(lost, [])
    }

    /// A program of the test's own renames a copy of Apple's `cat` over its own path, connects
    /// to a loopback listener and exits a set time later; the observer is polled when the
    /// connection arrives. Prints, for each lifetime, how many of the program's rows carried
    /// Apple's signature, for a reader that is told what the kernel held of the program and
    /// for one that is not. `TATTLE_SIM_ATTACK_RUNS` sets the runs per lifetime and reader,
    /// `TATTLE_SIM_LIFETIMES` the lifetimes in milliseconds, separated by commas.
    @MainActor
    func testAProgramThatRenamesASignedFileOverItselfConnectsAndExits() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let runs = environment["TATTLE_SIM_ATTACK_RUNS"].flatMap({ Int($0) }) else { throw XCTSkip("set TATTLE_SIM_ATTACK_RUNS to the runs per lifetime") }
        let lifetimes = environment["TATTLE_SIM_LIFETIMES"].map { $0.split(separator: ",").compactMap { Int($0) } } ?? [0, 1, 2, 5, 10, 20, 50]
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/cc"), "no compiler here")
        let folder = FileManager.default.temporaryDirectory.appending(path: "tattle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Renames its first argument over its second, connects to the port in its third and
        // exits as many milliseconds later as its fourth says.
        let source = """
            #include <arpa/inet.h>
            #include <netinet/in.h>
            #include <stdio.h>
            #include <stdlib.h>
            #include <string.h>
            #include <sys/socket.h>
            #include <unistd.h>
            int main(int argc, char **argv) {
                if (argc != 5 || rename(argv[1], argv[2]) != 0) return 2;
                int fd = socket(AF_INET, SOCK_STREAM, 0);
                struct sockaddr_in address;
                memset(&address, 0, sizeof address);
                address.sin_family = AF_INET;
                address.sin_port = htons((unsigned short)atoi(argv[3]));
                address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
                if (connect(fd, (struct sockaddr *)&address, sizeof address) != 0) return 1;
                usleep((useconds_t)atoi(argv[4]) * 1000);
                return 0;
            }

            """
        let file = folder.appending(path: "program.c"), built = folder.appending(path: "program")
        try Data(source.utf8).write(to: file)
        for (tool, arguments) in [("/usr/bin/cc", ["-o", built.path, file.path]), ("/usr/bin/codesign", ["--force", "--sign", "-", built.path])] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardError = FileHandle.nullDevice
            try process.run()
            if waitForExit(process) { XCTAssertEqual(process.terminationStatus, 0, "\(tool) \(arguments)") }
        }

        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, size) } }, 0)
        XCTAssertEqual(Darwin.listen(listener, 16), 0)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(listener, $0, &size) } }
        let port = UInt16(bigEndian: address.sin_port)

        // The programs' ends of the connections alone, as if both ends were on the local network.
        let sockets: @Sendable () throws -> [SocketEntry] = {
            try SocketTable.read().filter { $0.remotePort == port && SocketEntry.isLoopback($0.remoteAddress) }.map { entry in
                var entry = entry
                entry.localAddress = "10.99.0.2"
                entry.remoteAddress = "10.99.0.1"
                return entry
            }
        }
        func observer(told: Bool) throws -> NetworkObserver {
            let database = try AppDatabase.inMemory()
            let signatures = SignatureCache()
            return NetworkObserver(
                store: ConnectionStore(database: database), rules: try RuleStore(database: database),
                settings: try AppSettings(store: SettingsStore(database: database)),
                socketTable: sockets, signature: { signatures.signature(at: $0) },
                executable: { signatures.reading(of: $0, at: $1, lastSeen: told ? $2 : nil) })
        }
        let readers = [(label: "told what the kernel held", observer: try observer(told: true)),
                       (label: "not told", observer: try observer(told: false))]
        for reader in readers { await reader.observer.poll() }

        var number = 0
        for lifetime in lifetimes {
            for reader in readers {
                var signed = 0, unsigned = 0, pathless = 0, missing = 0, failed = 0
                for _ in 0..<runs {
                    number += 1
                    let tool = folder.appending(path: "tool-\(number)"), staged = folder.appending(path: "staged-\(number)")
                    try FileManager.default.copyItem(at: built, to: tool)
                    try FileManager.default.copyItem(atPath: "/bin/cat", toPath: staged.path)
                    var pid: pid_t = 0
                    let command = [tool.path, staged.path, tool.path, String(port), String(lifetime)]
                    let argv = command.map { strdup($0) } + [nil]
                    defer { argv.forEach { free($0) } }
                    guard posix_spawn(&pid, tool.path, nil, nil, argv, environ) == 0 else {
                        failed += 1
                        continue
                    }
                    var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                    guard Darwin.poll(&waiting, 1, 5000) == 1 else {
                        kill(pid, SIGKILL)
                        waitpid(pid, nil, 0)
                        failed += 1
                        continue
                    }
                    let connection = Darwin.accept(listener, nil, nil)
                    await reader.observer.poll()
                    if let owner = reader.observer.snapshot?.connections.first(where: { $0.connection.pid == pid })?.owner {
                        if owner.path == nil {
                            pathless += 1
                        } else if owner.signature?.identifier == "com.apple.cat" {
                            signed += 1
                        } else {
                            unsigned += 1
                            XCTAssertNil(owner.signature, "neither Apple's file nor no signer")
                        }
                    } else {
                        missing += 1
                    }
                    Darwin.close(connection)
                    var status: Int32 = 0
                    waitpid(pid, &status, 0)
                    if status != 0 { failed += 1 }
                    try? FileManager.default.removeItem(at: tool)
                    try? FileManager.default.removeItem(at: staged)
                    await reader.observer.poll()
                }
                print("SIM attack lifetime \(lifetime) ms, \(reader.label): runs \(runs), signed as Apple's file \(signed), no signer \(unsigned), no path \(pathless), no row \(missing), program failures \(failed)")
            }
        }
    }
}
