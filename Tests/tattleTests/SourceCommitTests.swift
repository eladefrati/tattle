import XCTest

/// What scripts/source-commit.sh reads for make app to record, in throwaway repositories.
final class SourceCommitTests: XCTestCase {
    private var root: URL { URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private var script: URL { root.appending(path: "scripts/source-commit.sh") }

    private var directory: URL!

    // The person's own git configuration, such as commit signing, stays out of the fixtures.
    private let environment = [
        "PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "user", "GIT_AUTHOR_EMAIL": "user@example.com",
        "GIT_COMMITTER_NAME": "user", "GIT_COMMITTER_EMAIL": "user@example.com",
    ]

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "source-commit-\(getpid())-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let directory = directory!
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    }

    @discardableResult
    private func run(_ arguments: [String], in folder: URL, executable: String = "/usr/bin/git") throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if waitForExit(process) { XCTAssertEqual(process.terminationStatus, 0, "\(executable) \(arguments)") }
        return text.trimmingCharacters(in: .newlines)
    }

    private func read(in folder: URL) throws -> String {
        try run([script.path], in: folder, executable: "/bin/sh")
    }

    private func commit(_ repository: URL, _ message: String) throws {
        try message.write(to: repository.appending(path: "file"), atomically: true, encoding: .utf8)
        try run(["add", "file"], in: repository)
        try run(["commit", "-q", "-m", message], in: repository)
    }

    /// A repository with two commits.
    private func repository() throws -> URL {
        let repository = directory.appending(path: "repo")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        try run(["init", "-q", "-b", "main"], in: repository)
        try commit(repository, "one")
        try commit(repository, "two")
        return repository
    }

    func testACleanTreeIsHeadsCommit() throws {
        let repository = try repository()
        XCTAssertEqual(try read(in: repository), try run(["rev-parse", "--short", "HEAD"], in: repository))
    }

    func testAChangedTreeIsDirty() throws {
        let repository = try repository()
        let head = try run(["rev-parse", "--short", "HEAD"], in: repository)
        try "changed".write(to: repository.appending(path: "file"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try read(in: repository), "\(head)-dirty")
    }

    /// Even when git is set to leave untracked files out of its status.
    func testAnUntrackedFileIsDirty() throws {
        let repository = try repository()
        let head = try run(["rev-parse", "--short", "HEAD"], in: repository)
        try run(["config", "status.showUntrackedFiles", "no"], in: repository)
        try "new".write(to: repository.appending(path: "untracked"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try read(in: repository), "\(head)-dirty")
    }

    func testAShallowCloneHasItsCommit() throws {
        let repository = try repository()
        let clone = directory.appending(path: "shallow")
        // A plain path would be copied whole; file:// makes --depth count.
        try run(["clone", "-q", "--depth", "1", "-b", "main", "file://\(repository.path)", clone.path], in: directory)
        XCTAssertEqual(try read(in: clone), try run(["rev-parse", "--short", "HEAD"], in: repository))
    }

    /// Commits this repository's own copies of `files` in `repository`.
    private func commitCopies(of files: [String], in repository: URL) throws {
        for file in files {
            let copy = repository.appending(path: file)
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: root.appending(path: file), to: copy)
        }
        try run(["add"] + files, in: repository)
        try run(["commit", "-q", "-m", "copies"], in: repository)
    }

    /// `tree` of `repository` as git packs it for a source archive, unpacked.
    private func unpackedArchive(of repository: URL, _ tree: String = "HEAD") throws -> URL {
        let name = UUID().uuidString
        let archive = directory.appending(path: "\(name).tar"), unpacked = directory.appending(path: name)
        try run(["archive", "-o", archive.path, tree], in: repository)
        try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: true)
        try run(["-xf", archive.path], in: unpacked, executable: "/usr/bin/tar")
        return unpacked
    }

    private let placeholder = [".gitattributes", "scripts/archive-commit"]

    /// Skips when these sources are themselves an unpacked archive: git has filled the placeholder.
    private func requireUnfilledPlaceholder() throws {
        let text = try String(contentsOf: root.appending(path: "scripts/archive-commit"), encoding: .utf8)
        try XCTSkipUnless(text.contains("$Format"), "the sources are an unpacked archive, whose placeholder is filled")
    }

    func testASourceArchiveHasTheCommitItWasPackedFrom() throws {
        try requireUnfilledPlaceholder()
        let repository = try repository()
        try commitCopies(of: placeholder, in: repository)
        let head = try run(["rev-parse", "--short", "HEAD"], in: repository)
        XCTAssertEqual(try read(in: try unpackedArchive(of: repository)), head)
        XCTAssertEqual(try read(in: repository), head, "the checkout still reads git")
    }

    /// git fills the placeholder only for a commit, so an archive of a bare tree, like a copy of
    /// the files made without git, holds it as it is committed.
    func testAnArchiveThatNamesNoCommitHasNone() throws {
        try requireUnfilledPlaceholder()
        let repository = try repository()
        XCTAssertEqual(try read(in: try unpackedArchive(of: repository)), "", "no placeholder")
        try commitCopies(of: placeholder, in: repository)
        let unpacked = try unpackedArchive(of: repository, "HEAD^{tree}")
        XCTAssertTrue(try String(contentsOf: unpacked.appending(path: "scripts/archive-commit"), encoding: .utf8).contains("$Format"))
        XCTAssertEqual(try read(in: unpacked), "")
    }

    /// Nothing shows whether an unpacked archive was changed, so make release refuses one though
    /// it names its commit. A stand-in swift ends the release of the checkout at its first build.
    func testAReleaseIsBuiltFromACheckoutNotAnArchive() throws {
        let repository = try repository()
        try commitCopies(of: placeholder + ["Makefile", "Resources/Info.plist", "scripts/source-commit.sh", "scripts/release-version.sh"], in: repository)
        let tools = directory.appending(path: "tools"), swift = tools.appending(path: "swift")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        try "#!/bin/sh\necho 'the build started' >&2\nexit 1\n".write(to: swift, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: swift.path)

        for (folder, builds) in [(repository, true), (try unpackedArchive(of: repository), false)] {
            let process = Process(), errors = Pipe()
            process.executableURL = URL(filePath: "/usr/bin/make")
            process.arguments = ["release"]
            process.currentDirectoryURL = folder
            process.environment = environment.merging(["PATH": "\(tools.path):/usr/bin:/bin:/usr/sbin"]) { $1 }
            process.standardOutput = FileHandle.nullDevice
            process.standardError = errors
            try process.run()
            let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            guard waitForExit(process) else { continue }
            XCTAssertNotEqual(process.terminationStatus, 0)
            XCTAssertEqual(message.contains("the build started"), builds, message)
            XCTAssertEqual(message.contains("a release is built from a git checkout with no changes"), !builds, message)
        }
    }

    /// Its own commit would be another repository's.
    func testACopyInsideAnotherRepositoryHasNone() throws {
        let repository = try repository()
        let copy = repository.appending(path: "copy")
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        XCTAssertEqual(try read(in: copy), "")
    }

    func testARepositoryWithoutCommitsHasNone() throws {
        let empty = directory.appending(path: "empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try run(["init", "-q"], in: empty)
        XCTAssertEqual(try read(in: empty), "")
    }
}
