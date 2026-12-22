import XCTest
@testable import tattle

final class LoginItemsTests: XCTestCase {
    private let user = "CD21E3B6-0000-0000-0000-000000000001"

    /// A small archive in the shape of BackgroundItems-v16.btm.
    private func fixture() throws -> Data {
        let developer = BTMRecord(["name": "Acme Inc", "identifier": "Acme Inc", "developerName": "Acme Inc"], type: 0x20, disposition: 2, items: ["8.com.acme.updater"])
        let agent = BTMRecord(["name": "Acme Updater", "identifier": "8.com.acme.updater", "developerName": "Acme Inc", "teamIdentifier": "ABCDE12345", "executablePath": "/Library/Acme/updater", "container": "Acme Inc"], type: 0x10008, disposition: 9, url: "file:///Library/LaunchAgents/com.acme.updater.plist")
        let app = BTMRecord(["name": "Magnet", "identifier": "2.com.example.magnet", "bundleIdentifier": "com.example.magnet"], type: 0x2, disposition: 3, url: "file:///Applications/Magnet.app/")
        let helper = BTMRecord(["name": "magnetLauncher", "identifier": "4.com.example.magnetLauncher", "bundleIdentifier": "com.example.magnetLauncher", "container": "2.com.example.magnet"], type: 0x4, disposition: 10, url: "Contents/Library/LoginItems/magnetLauncher.app")
        let importer = BTMRecord(["name": "Foo.mdimporter", "identifier": "64.com.example.foo", "container": "2.com.example.magnet"], type: 0x40, disposition: 11)
        let unnamed = BTMRecord(["identifier": "Unknown Developer"], type: 0x20, disposition: 10)
        let systemDeveloper = BTMRecord(["name": "Acme Inc", "identifier": "Acme Inc", "developerName": "Acme Inc"], type: 0x20, disposition: 2)
        return archive([
            user: [developer, agent, app, helper, importer, unnamed],
            "FFFFEEEE-DDDD-CCCC-BBBB-AAAA00000000": [systemDeveloper],
        ])
    }

    private func archive(_ itemsByUser: [String: [BTMRecord]]) -> Data {
        let storage = BTMStorage(itemsByUser: itemsByUser)
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.setClassName("Storage", for: BTMStorage.self)
        archiver.setClassName("ItemRecord", for: BTMRecord.self)
        archiver.encode(storage, forKey: LoginItemsDatabase.storeKey)
        archiver.encode(16, forKey: "version")
        archiver.finishEncoding()
        return archiver.encodedData
    }

    func testParsesKindsDispositionAndJoins() throws {
        let db = try LoginItemsDatabase.parse(fixture(), account: user)
        XCTAssertEqual(db.version, 16)
        XCTAssertEqual(db.items.count, 6, "the developer group is kept once across users")
        let byId = Dictionary(uniqueKeysWithValues: db.items.map { ($0.identifier, $0) })

        let agent = try XCTUnwrap(byId["8.com.acme.updater"])
        XCTAssertEqual(agent.kind, .agent)
        XCTAssertTrue(agent.legacy)
        XCTAssertTrue(agent.enabled); XCTAssertFalse(agent.allowed); XCTAssertFalse(agent.hidden); XCTAssertTrue(agent.notified)
        XCTAssertEqual(agent.url, "file:///Library/LaunchAgents/com.acme.updater.plist")
        XCTAssertEqual(agent.teamIdentifier, "ABCDE12345")
        XCTAssertEqual(agent.container, "Acme Inc")

        let app = try XCTUnwrap(byId["2.com.example.magnet"])
        XCTAssertEqual(app.kind, .app)
        XCTAssertTrue(app.enabled && app.allowed)
        XCTAssertFalse(app.legacy)

        XCTAssertEqual(byId["4.com.example.magnetLauncher"]?.kind, .loginItemHelper)
        XCTAssertEqual(byId["4.com.example.magnetLauncher"]?.url, "Contents/Library/LoginItems/magnetLauncher.app")
        XCTAssertEqual(byId["64.com.example.foo"]?.kind, .spotlightImporter)
        XCTAssertFalse(byId["64.com.example.foo"]!.isStartupItem)
        XCTAssertTrue(byId["64.com.example.foo"]!.isExtension)
        XCTAssertEqual(byId["Acme Inc"]?.kind, .other(type: 0x20))
        XCTAssertEqual(byId["Unknown Developer"]?.name, "Unknown Developer", "falls back to the identifier")
    }

    /// The file holds a list for each account on the Mac, and lists for macOS's own accounts,
    /// where the daemons are. The items are this account's and those: another account's say
    /// nothing of what starts in this one, whichever comes first.
    func testTheItemsAreThisAccountsAndTheSystems() throws {
        func app(_ name: String, disposition: Int) -> BTMRecord {
            BTMRecord(["name": name, "identifier": "2.com.example.\(name)", "bundleIdentifier": "com.example.\(name)"], type: 0x2, disposition: disposition)
        }
        let first = "11111111-0000-0000-0000-000000000001", second = "22222222-0000-0000-0000-000000000002"
        let data = archive([
            first: [app("shared", disposition: 2), app("first", disposition: 3)],
            second: [app("shared", disposition: 3), app("second", disposition: 3)],
            "FFFFEEEE-DDDD-CCCC-BBBB-AAAA00000000": [BTMRecord(["name": "Acme Inc", "identifier": "Acme Inc"], type: 0x20, disposition: 2)],
            "FFFFEEEE-DDDD-CCCC-BBBB-AAAAFFFFFFFE": [BTMRecord(["name": "Acme Helper", "identifier": "16.com.acme.helper"], type: 0x10010, disposition: 3)],
        ])
        for (account, own, sharedIsOn) in [(first, "first", false), (second, "second", true), (second.lowercased(), "second", true)] {
            let items = try LoginItemsDatabase.parse(data, account: account).items
            XCTAssertEqual(Set(items.map(\.identifier)), ["2.com.example.shared", "2.com.example.\(own)", "Acme Inc", "16.com.acme.helper"], account)
            XCTAssertEqual(items.first { $0.identifier == "2.com.example.shared" }?.enabled, sharedIsOn, account)
        }
    }

    func testRejectsForeignArchive() {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode("not a storage" as NSString, forKey: LoginItemsDatabase.storeKey)
        archiver.finishEncoding()
        XCTAssertThrowsError(try LoginItemsDatabase.parse(archiver.encodedData, account: user))
        XCTAssertThrowsError(try LoginItemsDatabase.parse(Data("junk".utf8), account: user))
    }

    func testThisMachineDatabaseParses() throws {
        let db = try LoginItemsDatabase.readCurrentOrSkip()
        XCTAssertGreaterThanOrEqual(db.version, 13)
        XCTAssertFalse(db.items.isEmpty)
        XCTAssertTrue(db.items.allSatisfy { !$0.identifier.isEmpty })

        // Older schema versions left on disk should parse too.
        let files = try FileManager.default.contentsOfDirectory(at: LoginItemsDatabase.folder, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "btm" {
            XCTAssertNoThrow(try LoginItemsDatabase.parse(Data(contentsOf: file), account: user), file.lastPathComponent)
        }
        guard db.items.contains(where: { $0.kind == .app }) else { throw XCTSkip("no app opens at login on this Mac") }
    }
}

extension LoginItemsDatabase {
    /// This Mac's database, or a skip when there is none or the test runner has no Full Disk
    /// Access, without which macOS refuses to list the folder.
    static func readCurrentOrSkip() throws -> LoginItemsDatabase {
        do {
            return try readCurrent()
        } catch ReadError.cannotList(let reason) {
            throw XCTSkip("the login-items folder cannot be listed without Full Disk Access: \(reason)")
        } catch ReadError.noDatabase {
            throw XCTSkip("no login-items database here")
        }
    }
}
