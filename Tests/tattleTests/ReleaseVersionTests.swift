import XCTest

/// What scripts/release-version.sh accepts as a release's two numbers, over throwaway
/// Info.plist files.
final class ReleaseVersionTests: XCTestCase {
    private var script: URL {
        URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "scripts/release-version.sh")
    }

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "release-version-\(getpid())-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let directory = directory!
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    }

    /// The script's output and exit status over an Info.plist holding these keys, with these
    /// arguments before the file's path.
    private func read(_ info: [String: Any], _ arguments: [String] = []) throws -> (output: String, status: Int32) {
        let plist = directory.appending(path: "Info-\(UUID().uuidString).plist")
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: plist)
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = [script.path] + arguments + [plist.path]
        process.environment = ["PATH": "/usr/bin:/bin"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard waitForExit(process) else { return (text, -1) }
        return (text, process.terminationStatus)
    }

    private let version = "CFBundleShortVersionString", build = "CFBundleVersion"

    func testAReleasesNumbersPrintTheVersion() throws {
        XCTAssertEqual(try read([version: "2026.11.23", build: "20261123"]).output, "2026.11.23\n")
        XCTAssertEqual(try read([version: "2026.11.23", build: "20261123"]).status, 0)
        XCTAssertEqual(try read([version: "2027.1.2", build: "20270102"]).status, 0)
    }

    func testAnyOtherVersionIsRefused() throws {
        for value in ["0.0.0", "2026.11.0", "2026.13.1", "2026.01.1", "2026.11.17.1", "v2026.11.23", "2026.11.23\n", "2026.11.23\n2026.11.24", ""] {
            let result = try read([version: value, build: "20261123"])
            XCTAssertEqual(result.status, 1, value)
            XCTAssertEqual(result.output, "", value)
        }
        XCTAssertEqual(try read([build: "20261123"]).status, 1, "no version")
    }

    /// The build number is the version as YYYYMMNN, the month and N padded to two digits.
    func testAnyOtherBuildNumberIsRefused() throws {
        for value in ["1", "0", "2026112", "20261124", "202611023", "020261123", "2026.11.23", "", "20261123\n"] {
            XCTAssertEqual(try read([version: "2026.11.23", build: value]).status, 1, value)
        }
        XCTAssertEqual(try read([version: "2026.11.23"]).status, 1, "no build number")
    }

    /// A release is started by its tag, which must name the version committed at its commit.
    func testATagMustNameTheCommittedVersion() throws {
        let release: [String: Any] = [version: "2026.11.23", build: "20261123"]
        XCTAssertEqual(try read(release, ["--tag", "v2026.11.23"]).output, "2026.11.23\n")
        XCTAssertEqual(try read(release, ["--tag", "v2026.11.23"]).status, 0)
        for tag in ["v2026.11.24", "2026.11.23", "v2026.11.23.1", "v2026.11.2", "", "v2026.11.23\n"] {
            let result = try read(release, ["--tag", tag])
            XCTAssertEqual(result.status, 1, tag)
            XCTAssertEqual(result.output, "", tag)
        }
        XCTAssertEqual(try read([version: "2026.11.23", build: "20261124"], ["--tag", "v2026.11.23"]).status, 1, "the build number still counts")
    }
}
