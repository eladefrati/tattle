import Foundation
import XCTest

/// macOS scans a program's file when a program it has not seen is started, and lets the program
/// run its first instruction once that is done. A program killed before then is still scanned.
/// The scan opens the file, and a little later opens its path again. If the file was deleted or
/// emptied between the two, or replaced by one that is no program, the service that scans,
/// syspolicyd, crashes. A FIFO put there would keep the second opening waiting for a writer, and
/// the scans are made one at a time. So none of that is done to the file of a program a test
/// started before its scan is done. Another program's file may take its place at any time. A
/// script started by its path is scanned too, but one deleted early only fails its scan. Seen on
/// macOS 26.7.
enum LaunchScans {
    struct Unfinished: Error {}

    /// Returns once every program started before the call has been scanned: starts a program
    /// macOS has not seen, whose scan comes after theirs, and waits until it has run.
    static func finish() throws {
        let program = FileManager.default.temporaryDirectory.appending(path: "scanned-last-\(UUID().uuidString)")
        let probe = Bundle(for: BuildTests.self).bundleURL.deletingLastPathComponent().appending(path: "tattle-broker-probe")
        try FileManager.default.copyItem(at: probe, to: program)
        // An identifier of its own gives the copy a code hash of its own.
        try run(URL(filePath: "/usr/bin/codesign"), ["--force", "--sign", "-", "--identifier", program.lastPathComponent, program.path], status: 0)
        // With no arguments the probe prints its usage and exits.
        try run(program, [], status: 2)
        try FileManager.default.removeItem(at: program)
    }

    /// Deletes `folder` and the programs in it that a test started, once they have been
    /// scanned. If the scans do not finish, fails the test and leaves the folder.
    static func delete(_ folder: URL, file: StaticString = #filePath, line: UInt = #line) {
        do {
            try finish()
            try FileManager.default.removeItem(at: folder)
        } catch {
            XCTFail("left \(folder.path): \(error)", file: file, line: line)
        }
    }

    private static func run(_ program: URL, _ arguments: [String], status: Int32) throws {
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(60)
        while process.isRunning && Date() < deadline { usleep(5_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) } else if process.terminationStatus == status { return }
        throw Unfinished()
    }
}
