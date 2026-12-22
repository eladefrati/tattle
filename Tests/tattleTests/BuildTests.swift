import XCTest
@testable import tattle

/// Checks on how `make app` builds the bundle and `make release` checks it, read from make's
/// dry run, so make builds nothing.
final class BuildTests: XCTestCase {
    private var repository: URL { URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    private func recipe(_ variables: [String], target: String = "app", environment: [String: String] = [:], status: Int32 = 0) throws -> [String] {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/make")
        process.arguments = ["-n", "-C", repository.path, target] + variables
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if waitForExit(process) { XCTAssertEqual(process.terminationStatus, status, "make \(target) \(variables)") }
        return text.split(separator: "\n").map(String.init)
    }

    /// Without the hardened runtime, launching Tattle with DYLD_INSERT_LIBRARIES runs foreign
    /// code inside a process the broker accepts (ADR-0003), and the broker refuses such callers.
    /// The dry run prints the whole signing conditional, so this covers ad hoc and an Apple
    /// identity at once.
    func testEverySigningUsesTheHardenedRuntime() throws {
        let signing = try recipe(["SIGN_IDENTITY="]).filter { $0.contains("codesign --force") }
        XCTAssertEqual(signing.count, 4, "two signings in each branch")
        for line in signing {
            XCTAssertTrue(line.contains("--options runtime"), line)
        }
    }

    /// The signing step as make prints it for each branch, run with a stand-in codesign that fails
    /// for the broker alone. Going on would leave the error to a later check, which names another
    /// cause.
    func testAFailedBrokerSigningStopsTheBuild() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "signing-\(getpid())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let codesign = directory.appending(path: "codesign"), log = directory.appending(path: "log")
        try """
            #!/bin/sh
            for path; do :; done
            echo "$path" >> "$SIGNING_LOG"
            case "$path" in */tattle-capture-broker) exit "$BROKER_STATUS" ;; esac

            """.write(to: codesign, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codesign.path)

        for identity in ["", "-"] {
            let lines = try recipe(["SIGN_IDENTITY=\(identity)"])
            let start = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("if [ -n \"\(identity)\" ]") })
            let step = command(lines, from: start)
            for (status, signed) in [("0", 2), ("1", 1)] {
                try? FileManager.default.removeItem(at: log)
                let result = try sh(step, environment: ["PATH": "\(directory.path):/usr/bin:/bin", "SIGNING_LOG": log.path, "BROKER_STATUS": status])
                XCTAssertEqual(result.status == 0, status == "0", "identity \"\(identity)\", codesign exits \(status) for the broker")
                let calls = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
                XCTAssertEqual(calls.count, signed, "identity \"\(identity)\": \(calls)")
            }
        }
    }

    /// make app records the commit under the key Settings reads, and leaves both version
    /// numbers as the source's Info.plist holds them.
    func testEveryBuildRecordsItsCommitAndKeepsTheCommittedVersion() throws {
        let lines = try recipe(["SIGN_IDENTITY=-"])
        XCTAssertTrue(lines.contains { $0.contains("plutil -replace \(AppVersion.sourceCommitKey) ") })
        for key in [AppVersion.versionKey, "CFBundleVersion"] {
            XCTAssertFalse(lines.contains { $0.contains("plutil -replace \(key) ") }, key)
        }
        XCTAssertTrue(lines.contains("cp Resources/Info.plist build/Tattle.app/Contents/Info.plist"))
    }

    /// A release takes its version from the source's Info.plist, and one given on the command
    /// line or in the environment changes nothing.
    func testTheReleaseTakesItsVersionFromInfoPlistOnly() throws {
        let data = try Data(contentsOf: repository.appending(path: "Resources/Info.plist"))
        let info = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let version = try XCTUnwrap(info[AppVersion.versionKey] as? String)
        let dist = FileManager.default.temporaryDirectory.appending(path: "dist-\(getpid())")
        let lines = try recipe(["VERSION=9999.1.1", "DISTDIR=\(dist.path)"], target: "release", environment: ["VERSION": "9999.1.2"])
        XCTAssertFalse(lines.contains { $0.contains("9999.1.") })
        XCTAssertTrue(lines.contains { $0.contains("Tattle-\(version).zip") }, version)
        XCTAssertTrue(lines.contains("sh scripts/release-version.sh >/dev/null"), "checks both numbers")
    }

    /// What the ad-hoc signing line actually does, not just what it says: a copy of the
    /// broker probe signed with its options, launched with DYLD_INSERT_LIBRARIES, must not
    /// run the library. A copy signed without them must, or the library would prove nothing.
    func testAdHocSigningKeepsInjectedLibrariesOut() throws {
        let line = try XCTUnwrap(try recipe(["SIGN_IDENTITY="]).first { $0.contains("codesign --force") && $0.contains("--sign -") })
        let options = Array(line.split(separator: " ").map(String.init).drop { $0 != "codesign" }.dropFirst().prefix { !$0.contains("Tattle.app") })

        // With System Integrity Protection off, macOS loads the library into a hardened
        // program too (seen on a hosted CI runner), so the Mac cannot show what the options do.
        let csrutil = Process(), status = Pipe()
        csrutil.executableURL = URL(fileURLWithPath: "/usr/bin/csrutil")
        csrutil.arguments = ["status"]
        csrutil.standardOutput = status
        try csrutil.run()
        csrutil.waitUntilExit()
        let protection = String(decoding: status.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard protection.contains("enabled") else { throw XCTSkip("System Integrity Protection is not enabled: \(protection)") }

        let directory = FileManager.default.temporaryDirectory.appending(path: "inject-\(getpid())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "inject.c")
        try #"""
            #include <stdio.h>
            #include <stdlib.h>
            __attribute__((constructor)) static void injected(void) {
                FILE *out = fopen(getenv("INJECT_MARKER"), "w");
                if (out) fclose(out);
            }
            """#.write(to: source, atomically: true, encoding: .utf8)
        let library = directory.appending(path: "inject.dylib")
        try run("/usr/bin/clang", ["-dynamiclib", source.path, "-o", library.path])

        let probe = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "tattle-broker-probe")
        for (name, signing) in [("ad-hoc", options), ("plain", ["--force", "--sign", "-"])] {
            let copy = directory.appending(path: "probe-\(name)")
            try FileManager.default.copyItem(at: probe, to: copy)
            try run("/usr/bin/codesign", signing + [copy.path])
            let marker = directory.appending(path: "\(name).marker")
            // No arguments: the probe prints its usage and exits, after any library has loaded.
            try run(copy.path, [], environment: ["DYLD_INSERT_LIBRARIES": library.path, "INJECT_MARKER": marker.path], status: 2)
            XCTAssertEqual(FileManager.default.fileExists(atPath: marker.path), name == "plain", "\(name), signed with \(signing)")
        }
    }

    /// The step that reads what each binary records about its build, run as make prints it over
    /// small programs standing in for the app's: a slice built for another macOS than the one
    /// Info.plist names as the oldest is refused, whichever binary holds it.
    func testABinaryBuiltForAnotherMacOSThanInfoPlistNamesIsRefused() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "floor-\(getpid())")
        let contents = directory.appending(path: "Tattle.app/Contents")
        try FileManager.default.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let lines = try recipe(["SIGN_IDENTITY=-", "APPDIR=\(directory.path)/Tattle.app"])
        let step = command(lines, from: try XCTUnwrap(lines.firstIndex { $0.contains("--show-sdk-version") }))
        try FileManager.default.copyItem(at: repository.appending(path: "Resources/Info.plist"), to: contents.appending(path: "Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: contents.appending(path: "Info.plist")), format: nil)
        let floor = try XCTUnwrap((info as? [String: Any])?["LSMinimumSystemVersion"] as? String)

        let source = directory.appending(path: "main.c")
        try "int main(void) { return 0; }\n".write(to: source, atomically: true, encoding: .utf8)
        func program(_ name: String, arm64: String, x86_64: String) throws -> URL {
            let slices = try [("arm64", arm64), ("x86_64", x86_64)].map { architecture, version in
                let slice = directory.appending(path: "\(name)-\(architecture)")
                try run("/usr/bin/clang", ["-arch", architecture, "-mmacosx-version-min=\(version)", source.path, "-o", slice.path])
                return slice
            }
            let program = directory.appending(path: name)
            try run("/usr/bin/lipo", ["-create"] + slices.map(\.path) + ["-output", program.path])
            return program
        }
        let right = try program("right", arm64: floor, x86_64: floor)
        let older = try program("older", arm64: floor, x86_64: "15.0"), newer = try program("newer", arm64: "\(floor).1", x86_64: floor)
        let cases: [(app: URL, broker: URL, refused: String?)] = [
            (right, right, nil),
            (older, right, "tattle (x86_64) is built for macOS 15.0 or later, not \(floor)"),
            (right, newer, "tattle-capture-broker (arm64) is built for macOS \(floor).1 or later, not \(floor)"),
        ]
        for (app, broker, refused) in cases {
            for (name, program) in [("tattle", app), ("tattle-capture-broker", broker)] {
                let copy = contents.appending(path: "MacOS/\(name)")
                try? FileManager.default.removeItem(at: copy)
                try FileManager.default.copyItem(at: program, to: copy)
            }
            let result = try sh(step)
            XCTAssertEqual(result.status, refused == nil ? 0 : 1, "\(refused ?? "the floor in every slice"): \(result.errors)")
            if let refused { XCTAssertTrue(result.errors.contains(refused), result.errors) }
        }
    }

    /// What the release's check for an account's path does, run as make prints it, over a
    /// folder standing in for the built app. A program stores a short string inside its
    /// instructions, in pieces; read as text, the instruction after the first piece of
    /// "/Users/Shared" would end the name of an account no file names.
    func testTheReleaseRefusesAnotherAccountsPathAndNotAProgramsInstructions() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "paths-\(getpid())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let dist = directory.appending(path: "dist")
        let lines = try recipe(["DISTDIR=\(dist.path)"], target: "release")
        // The check is the command after the one that looks for the built app.
        let start = try XCTUnwrap(lines.firstIndex(of: "test -d \(dist.path)/Tattle.app")) + 1
        let end = lines[start...].firstIndex { !$0.hasSuffix("\\") } ?? lines.endIndex - 1
        let check = lines[start...end].joined(separator: "\n")

        // The instructions an Intel build makes of the string: a move of its first eight bytes,
        // then a conditional move, whose first byte is the letter H.
        let instructions = "0x48, 0xbf, 0x2f, 0x55, 0x73, 0x65, 0x72, 0x73, 0x2f, 0x53, 0x48, 0x0f, 0x45, 0xfa"
        func program(_ name: String, strings: [String]) throws -> URL {
            let source = directory.appending(path: "\(name).c")
            let held = strings.map { "\"\($0)\"" }.joined(separator: ", ")
            try """
                __asm__(".text\\n.byte \(instructions)\\n.p2align 4");
                const char *held[] = { \(held) };
                int main(void) { return 0; }
                """.write(to: source, atomically: true, encoding: .utf8)
            let program = directory.appending(path: name)
            try run("/usr/bin/clang", ["-arch", "arm64", "-arch", "x86_64", source.path, "-o", program.path])
            return program
        }
        let text = directory.appending(path: "text")
        try Data("<string>/Users/other</string>\n".utf8).write(to: text)

        let cases: [(file: URL, refused: String?)] = [
            (try program("instructions", strings: ["/Users/runner/work/x", "/Users/Shared"]), nil),
            (try program("under", strings: ["/Users/other/Library/x"]), "/Users/other"),
            (try program("whole", strings: ["/Users/Other User"]), "/Users/Other"),
            (try program("near", strings: ["/Users/runner2/x"]), "/Users/runner2"),
            (text, "/Users/other"),
        ]
        for (file, refused) in cases {
            let contents = dist.appending(path: "Tattle.app/Contents/MacOS")
            try? FileManager.default.removeItem(at: dist)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: file, to: contents.appending(path: "tattle"))

            let process = Process(), errors = Pipe()
            process.executableURL = URL(filePath: "/bin/sh")
            process.arguments = ["-c", check]
            process.currentDirectoryURL = repository
            process.standardOutput = FileHandle.nullDevice
            process.standardError = errors
            try process.run()
            let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            guard waitForExit(process) else { continue }
            XCTAssertEqual(process.terminationStatus, refused == nil ? 0 : 1, "\(file.lastPathComponent): \(message)")
            if let refused { XCTAssertTrue(message.hasSuffix(": \(refused)\n"), "\(file.lastPathComponent): \(message)") }
        }
    }

    /// The whole command that starts at `start` in make's dry run, which prints a command's
    /// continued lines as the Makefile has them.
    private func command(_ lines: [String], from start: Int) -> String {
        let end = lines[start...].firstIndex { !$0.hasSuffix("\\") } ?? lines.endIndex - 1
        return lines[start...end].joined(separator: "\n")
    }

    /// Runs one of the recipe's commands as make would, in the repository.
    private func sh(_ command: String, environment: [String: String]? = nil) throws -> (status: Int32, errors: String) {
        let process = Process(), errors = Pipe()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = repository
        if let environment { process.environment = environment }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(waitForExit(process))
        return (process.terminationStatus, message)
    }

    private func run(_ path: String, _ arguments: [String], environment: [String: String]? = nil, status: Int32 = 0) throws {
        let process = Process()
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        if waitForExit(process) { XCTAssertEqual(process.terminationStatus, status, "\(path) \(arguments)") }
    }
}
