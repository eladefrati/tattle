import XCTest
import os
@testable import tattle

final class SystemCommandTests: XCTestCase {
    /// A run that hangs would hold the tab that waits for it for good.
    func testAProgramThatDoesNotEndIsEndedAtTheLimit() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        // The second closes its outputs, so that only its exit is waited for.
        for closing in ["", " >&- 2>&-"] {
            let begun = Date()
            XCTAssertThrowsError(try SystemCommand.run("/bin/sh", ["-c", "echo $$ > '\(file.path)'; exec /bin/sleep 4\(closing)"], limit: 0.5)) {
                XCTAssertTrue($0 is SystemCommand.TimedOut, "\($0)")
            }
            XCTAssertLessThan(Date().timeIntervalSince(begun), 3, "[\(closing)]")
            let pid = try XCTUnwrap(Int32(String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
            let deadline = Date().addingTimeInterval(2)
            while ProcessTable.commandName(pid) != nil, Date() < deadline { usleep(10_000) }
            XCTAssertNil(ProcessTable.commandName(pid), "it does not run on [\(closing)]")
        }
    }

    /// A pipe holds 64 KB: a program that fills one waits for it to be read, whichever it is.
    func testBothOutputsAreReadAsTheyFill() throws {
        for (first, second) in [("STDERR", "STDOUT"), ("STDOUT", "STDERR")] {
            // Its own alarm ends it if nothing reads.
            let script = "alarm 4; print \(first) 'x' x 300000; print \(second) 'done'; exit 3"
            let result = try SystemCommand.run("/usr/bin/perl", ["-e", script])
            XCTAssertEqual(result.status, 3, "\(first) first")
            let (filled, short) = first == "STDERR" ? (result.stderr, result.stdout) : (result.stdout, result.stderr)
            XCTAssertEqual(filled.count, 300_000, "\(first) first")
            XCTAssertEqual(String(decoding: short, as: UTF8.self), "done", "\(first) first")
        }
    }

    func testRunsSideBySideEachGetTheirOwnOutput() {
        let printed = OSAllocatedUnfairLock(initialState: [Int: String]())
        DispatchQueue.concurrentPerform(iterations: 64) { index in
            let output = try? SystemCommand.run("/bin/echo", ["\(index)"]).stdout
            printed.withLock { $0[index] = output.map { String(decoding: $0, as: UTF8.self) } }
        }
        XCTAssertEqual(printed.withLock { $0 }, Dictionary(uniqueKeysWithValues: (0..<64).map { ($0, "\($0)\n") }))
    }

    func testAProgramThatCannotStartThrows() {
        XCTAssertThrowsError(try SystemCommand.run("/x/no-such-program", [])) { XCTAssertFalse($0 is SystemCommand.TimedOut) }
    }

    /// What a run that was ended leaves: a domain's jobs not known, with the reason, and the
    /// usage of others' processes blank.
    func testAnEndedRunReadsAsNotKnown() throws {
        let printed = try Launchctl.run(["print", "system"], limit: 0)
        XCTAssertEqual(LaunchctlState.domain("system", printed: printed).unread,
                       "launchctl print system failed with status 9: launchctl did not finish within 0 seconds")
        XCTAssertEqual(ProcessUsageFallback.read(pids: [1], limit: 0), [:])
        XCTAssertNotNil(ProcessUsageFallback.read(pids: [1])[1], "and with time to finish they are read")
        XCTAssertNil(LaunchctlState.domain("system", printed: try Launchctl.run(["print", "system"])).unread)
    }
}
