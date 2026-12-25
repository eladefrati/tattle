import XCTest
import os
@testable import tattle

/// macOS reads code by path with no time limit, and a FIFO opened for reading waits for a
/// writer: one put where a signature is read would hold the reading for good. Each FIFO here
/// is in a temporary folder of the test's own, and a reading that waits on one fails its test
/// and is then let go.
final class BlockingFileTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "tattle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    func testAFIFOAtThePathReadsAsNoCode() throws {
        let fifo = try makeFIFO(at: folder.appending(path: "tool"))
        XCTAssertEqual(read(at: fifo, waitingOn: fifo)?.signer, .unsigned)
        let link = folder.appending(path: "link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: fifo)
        XCTAssertEqual(read(at: link, waitingOn: fifo)?.signer, .unsigned, "through a link")
    }

    func testAFIFOAsABundlesExecutableReadsAsNoCode() throws {
        let app = try makeApp("Held")
        let fifo = try makeFIFO(at: app.executable)
        XCTAssertEqual(read(at: app.bundle.path, waitingOn: fifo)?.signer, .unsigned)

        // A bundle with no `Contents`: its executable is at the top.
        let flat = folder.appending(path: "Flat.bundle")
        try FileManager.default.createDirectory(at: flat, withIntermediateDirectories: true)
        try plist(executable: "Tool").write(to: flat.appending(path: "Info.plist"))
        let top = try makeFIFO(at: flat.appending(path: "Tool"))
        XCTAssertEqual(read(at: flat.path, waitingOn: top)?.signer, .unsigned, "a bundle with no Contents")
    }

    /// `Contents/CodeResources` is where a signature's list of resources was kept before
    /// `_CodeSignature`, and macOS still opens one that is there.
    func testAFIFOAsABundlesOldResourceListReadsAsNoCode() throws {
        let app = try makeApp("Sealed")
        let fifo = try makeFIFO(at: app.bundle.appending(path: "Contents/CodeResources"))
        XCTAssertEqual(read(at: app.bundle.path, waitingOn: fifo)?.signer, .unsigned)
        XCTAssertEqual(read(at: app.executable.path, waitingOn: fifo)?.signer, .unsigned, "read at its executable")
    }

    /// A signature can keep its entitlements in a file of their own beside its other files,
    /// and macOS opens one that is there: in an app, in a bundle with no `Contents`, and in a
    /// framework's version.
    func testAFIFOAsABundlesEntitlementsReadsAsNoCode() throws {
        let app = try makeApp("Entitled")
        let fifo = try makeFIFO(at: app.bundle.appending(path: "Contents/_CodeSignature/CodeEntitlements"))
        XCTAssertEqual(read(at: app.bundle.path, waitingOn: fifo)?.signer, .unsigned)
        XCTAssertEqual(read(at: app.executable.path, waitingOn: fifo)?.signer, .unsigned, "read at its executable")

        let flat = folder.appending(path: "Flat.bundle")
        try FileManager.default.createDirectory(at: flat.appending(path: "_CodeSignature"), withIntermediateDirectories: true)
        try plist(executable: "Tool").write(to: flat.appending(path: "Info.plist"))
        try FileManager.default.copyItem(atPath: "/bin/ls", toPath: flat.appending(path: "Tool").path)
        let top = try makeFIFO(at: flat.appending(path: "_CodeSignature/CodeEntitlements"))
        XCTAssertEqual(read(at: flat.path, waitingOn: top)?.signer, .unsigned, "a bundle with no Contents")
        XCTAssertEqual(read(at: flat.appending(path: "Tool").path, waitingOn: top)?.signer, .unsigned, "read at its executable")

        let framework = folder.appending(path: "Frame.framework"), version = framework.appending(path: "Versions/A")
        try FileManager.default.createDirectory(at: version.appending(path: "Resources"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: version.appending(path: "_CodeSignature"), withIntermediateDirectories: true)
        try plist(executable: "Tool").write(to: version.appending(path: "Resources/Info.plist"))
        try FileManager.default.copyItem(atPath: "/bin/ls", toPath: version.appending(path: "Tool").path)
        try FileManager.default.createSymbolicLink(atPath: framework.appending(path: "Versions/Current").path, withDestinationPath: "A")
        try FileManager.default.createSymbolicLink(atPath: framework.appending(path: "Tool").path, withDestinationPath: "Versions/Current/Tool")
        try FileManager.default.createSymbolicLink(atPath: framework.appending(path: "Resources").path, withDestinationPath: "Versions/Current/Resources")
        let inVersion = try makeFIFO(at: version.appending(path: "_CodeSignature/CodeEntitlements"))
        for path in [framework.path, version.path, version.appending(path: "Tool").path] {
            XCTAssertEqual(read(at: path, waitingOn: inVersion)?.signer, .unsigned, path)
        }
    }

    /// What a running program can do to its own path.
    func testAFIFORenamedOverARunningProgramReadsAsNoCode() throws {
        let tool = folder.appending(path: "tool")
        let process = try copyOfApplesProgram(at: tool)
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        try LaunchScans.finish()
        let pid = process.processIdentifier
        let path = try XCTUnwrap(ProcessTable.pidPath(pid))
        XCTAssertEqual(SignatureCache().signature(of: pid, at: path)?.signer, .apple)

        let fifo = try makeFIFO(at: folder.appending(path: "staged"))
        XCTAssertEqual(rename(fifo, tool.path), 0, "errno \(errno)")
        XCTAssertEqual(ProcessTable.pidPath(pid), path, "the kernel names the same path")
        let reading = returned(waitingOn: [path]) { SignatureCache().reading(of: pid, at: path) }
        XCTAssertEqual(reading?.signature?.signer, .unsigned)
    }

    /// The FIFO arrives after the file's signature was read and before the process is checked
    /// against the file: the check is of a file that is no longer the one read, and is not made.
    func testAFIFORenamedOverARunningProgramBeforeItsCheckIsNotOpened() throws {
        let tool = folder.appending(path: "tool")
        let process = try copyOfApplesProgram(at: tool)
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        try LaunchScans.finish()
        let pid = process.processIdentifier
        let path = try XCTUnwrap(ProcessTable.pidPath(pid))
        let fifo = try makeFIFO(at: folder.appending(path: "staged"))

        let swapped = OSAllocatedUnfairLock(initialState: false)
        let cache = SignatureCache(running: { pid in
            let state = RunningCode.state(of: pid)
            if swapped.withLock({ done in defer { done = true }; return !done }) { rename(fifo, tool.path) }
            return state
        })
        let reading = returned(waitingOn: [path]) { cache.reading(of: pid, at: path) }
        XCTAssertNotNil(reading)
        XCTAssertNil(reading?.signature, "the file that was read is not the one there now")
        XCTAssertEqual(reading?.isSettled, false)
    }

    /// The look at what a reading would open changes no reading of files and folders.
    func testFilesAndFoldersReadAsBefore() throws {
        let app = try makeApp("Plain")
        let helper = app.executable.deletingLastPathComponent().appending(path: "helper")
        try FileManager.default.copyItem(atPath: "/bin/cat", toPath: helper.path)
        try FileManager.default.createDirectory(at: app.executable.deletingLastPathComponent().appending(path: "folder"), withIntermediateDirectories: true)
        let tool = folder.appending(path: "plain-tool")
        try FileManager.default.copyItem(atPath: "/bin/ls", toPath: tool.path)
        let text = folder.appending(path: "text")
        try Data("not code".utf8).write(to: text)
        // A FIFO where no reading opens one.
        _ = try makeFIFO(at: folder.appending(path: "beside"))

        let cache = SignatureCache()
        for path in [app.bundle.path, app.executable.path, helper.path, tool.path, text.path, folder.path, folder.appending(path: "missing").path, "/bin/ls"] {
            let expected = CodeSignature.read(path: path)
            XCTAssertEqual(returned(waitingOn: []) { cache.signature(at: path) }, expected, path)
            XCTAssertEqual(cache.signature(at: path), expected, "kept: \(path)")
        }
        XCTAssertEqual(cache.signature(at: app.bundle.path)?.signer, .adHoc)
        XCTAssertEqual(cache.signature(at: tool.path)?.identifier, "com.apple.ls")
    }

    /// A socket is not opened by a path, so it holds no reading: an app that keeps one beside
    /// its executable reads as it does without it, and one where code is read reads as macOS
    /// reads it.
    func testASocketHoldsNoReadingAndChangesNone() throws {
        let app = try makeApp("Listening")
        let before = try XCTUnwrap(SignatureCache().signature(at: app.bundle.path))
        XCTAssertEqual(before.signer, .adHoc)
        try makeSocket(at: app.executable.deletingLastPathComponent().appending(path: "run.sock"))
        let cache = SignatureCache()
        XCTAssertEqual(returned(waitingOn: []) { cache.signature(at: app.bundle.path) }, before, "the bundle")
        XCTAssertEqual(returned(waitingOn: []) { cache.signature(at: app.executable.path) }, CodeSignature.read(path: app.executable.path), "its executable")
        XCTAssertEqual(CodeIdentity.of(cache.signature(at: app.bundle.path), path: app.bundle.path), CodeIdentity.of(before, path: app.bundle.path))

        let alone = folder.appending(path: "alone.sock")
        try makeSocket(at: alone)
        XCTAssertEqual(returned(waitingOn: []) { cache.signature(at: alone.path) }, CodeSignature.read(path: alone.path), "a socket at the path")
        let other = try makeApp("Socketed")
        try FileManager.default.removeItem(at: other.executable)
        try makeSocket(at: other.executable)
        XCTAssertEqual(returned(waitingOn: []) { cache.signature(at: other.bundle.path) }, CodeSignature.read(path: other.bundle.path), "a socket as the executable")
    }

    // MARK: -

    /// A process to start from a copy at `tool` of a program Apple signed, which runs until its
    /// input ends. The program is one of the developer tools, since macOS may refuse to run a
    /// copy of a program of its own.
    private func copyOfApplesProgram(at tool: URL) throws -> Process {
        let find = Process(), found = Pipe()
        find.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        find.arguments = ["--find", "strings"]
        find.standardOutput = found
        try find.run()
        let path = String(decoding: found.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if waitForExit(find) { XCTAssertEqual(find.terminationStatus, 0, "xcrun --find strings") }
        try FileManager.default.copyItem(atPath: path.trimmingCharacters(in: .whitespacesAndNewlines), toPath: tool.path)
        let process = Process()
        process.executableURL = tool
        process.standardInput = Pipe()
        process.standardOutput = FileHandle.nullDevice
        return process
    }

    private func read(at path: String, waitingOn fifo: String, file: StaticString = #filePath, line: UInt = #line) -> CodeSignature? {
        returned(waitingOn: [fifo], file: file, line: line) { SignatureCache().signature(at: path) }
    }

    /// What `read` returns, when it returns within `limit`. One that does not fails the test:
    /// it is waiting to open one of `fifos`, and is let go by opening their other ends, so no
    /// thread stays behind.
    private func returned<Value: Sendable>(
        within limit: TimeInterval = 5, waitingOn fifos: [String], file: StaticString = #filePath, line: UInt = #line,
        _ read: @escaping @Sendable () -> Value?
    ) -> Value? {
        let result = OSAllocatedUnfairLock<Value?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let value = read()
            result.withLock { $0 = value }
            done.signal()
        }
        if done.wait(timeout: .now() + limit) == .success { return result.withLock { $0 } }
        XCTFail("the reading had not returned after \(Int(limit)) s", file: file, line: line)
        let patience = Date().addingTimeInterval(30)
        while done.wait(timeout: .now() + .milliseconds(50)) != .success {
            guard Date() < patience else {
                XCTFail("the reading is still waiting, on something other than the FIFO", file: file, line: line)
                break
            }
            for fifo in fifos {
                // Succeeds only while a reader is waiting, which it lets go: it then reads the end of the file.
                let writer = open(fifo, O_WRONLY | O_NONBLOCK)
                if writer >= 0 { close(writer) }
            }
        }
        return nil
    }

    private func makeFIFO(at url: URL) throws -> String {
        try? FileManager.default.removeItem(at: url)
        guard mkfifo(url.path, 0o644) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return url.path
    }

    /// A socket bound at `url`. An address holds a short path only, so it is bound in the
    /// test's folder and moved to where it goes.
    private func makeSocket(at url: URL) throws {
        let short = folder.appending(path: "s").path
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(short.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, rename(short, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// An app of the test's own, signed ad hoc.
    private func makeApp(_ name: String) throws -> (bundle: URL, executable: URL) {
        let bundle = folder.appending(path: "\(name).app")
        let executable = bundle.appending(path: "Contents/MacOS/Tool")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/bin/ls", toPath: executable.path)
        try plist(executable: "Tool").write(to: bundle.appending(path: "Contents/Info.plist"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--force", "--sign", "-", bundle.path]
        process.standardError = FileHandle.nullDevice
        try process.run()
        if waitForExit(process) { XCTAssertEqual(process.terminationStatus, 0, "codesign \(bundle.path)") }
        return (bundle, executable)
    }

    private func plist(executable: String) throws -> Data {
        let info = ["CFBundleExecutable": executable, "CFBundleIdentifier": "com.example.blocking", "CFBundlePackageType": "APPL"]
        return try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    }
}
