import XCTest
@testable import tattle

final class AppVersionTests: XCTestCase {
    private let version = AppVersion.versionKey, commit = AppVersion.sourceCommitKey

    func testEveryCopyShowsItsVersionAndCommit() {
        XCTAssertEqual(AppVersion.text(info: [version: "2026.11.23", commit: "abc1234"]), "2026.11.23 (abc1234)")
        XCTAssertEqual(AppVersion.text(info: [version: "2026.1.12", commit: "abc1234-dirty"]), "2026.1.12 (abc1234-dirty)")
    }

    /// A build of a commit whose Info.plist holds no release's version, such as the placeholder.
    func testNoVersionShowsTheCommitAlone() {
        XCTAssertEqual(AppVersion.text(info: [commit: "abc1234"]), "abc1234")
        XCTAssertEqual(AppVersion.text(info: [version: "0.0.0", commit: "abc1234"]), "abc1234", "a placeholder")
        XCTAssertEqual(AppVersion.text(info: [version: "", commit: "abc1234-dirty"]), "abc1234-dirty")
    }

    /// A build whose commit could not be read, such as one from a copy of the files without git.
    func testNoCommitShowsTheVersionAlone() {
        XCTAssertEqual(AppVersion.text(info: [version: "2026.11.23"]), "2026.11.23")
        XCTAssertEqual(AppVersion.text(info: [version: "2026.11.23", commit: ""]), "2026.11.23")
    }

    /// A bare executable, which has no Info.plist.
    func testNeitherShowsAPlainWord() {
        XCTAssertEqual(AppVersion.text(info: [:]), "Unknown")
        XCTAssertEqual(AppVersion.text(info: [version: "0.0.0"]), "Unknown", "a placeholder")
        XCTAssertEqual(AppVersion.text(info: [version: "2026.11.0"]), "Unknown", "N counts from 1")
        XCTAssertEqual(AppVersion.text(info: [version: "2026.13.1"]), "Unknown", "no thirteenth month")
        XCTAssertEqual(AppVersion.text(info: [version: "2026.01.1"]), "Unknown", "the month without a leading zero")
        XCTAssertEqual(AppVersion.text(info: [version: "2026.11.17.1"]), "Unknown", "a day's version")
        XCTAssertEqual(AppVersion.text(info: [version: "2026.11.23\n"]), "Unknown")
    }
}
