import GRDB
import XCTest
@testable import tattle

final class SettingsStoreTests: XCTestCase {
    func testRoundTripAndDelete() throws {
        let store = SettingsStore(database: try AppDatabase.inMemory())
        XCTAssertNil(try store.string("a"))
        try store.set("a", "1")
        try store.set("a", "2")
        XCTAssertEqual(try store.string("a"), "2")
        try store.set("a", nil)
        XCTAssertNil(try store.string("a"))
    }
}

@MainActor
final class AppSettingsTests: XCTestCase {
    func testDefaultsThenPersistence() throws {
        let database = try AppDatabase.inMemory()
        let settings = try AppSettings(store: SettingsStore(database: database))
        XCTAssertEqual(settings.providerCommand, "")
        XCTAssertEqual(settings.promptInstructions, Prompt.defaultInstructions)
        XCTAssertTrue(settings.promptInstructionsAreDefault)
        XCTAssertEqual(settings.retentionDays, 30)
        XCTAssertTrue(settings.showThroughputInMenuBar)
        XCTAssertEqual(settings.appearance, .system)

        settings.providerCommand = "cat"
        settings.promptInstructions = "Be terse."
        settings.retentionDays = 7
        settings.showThroughputInMenuBar = false
        settings.appearance = .dark
        XCTAssertFalse(settings.promptInstructionsAreDefault)

        let reloaded = try AppSettings(store: SettingsStore(database: database))
        XCTAssertEqual(reloaded.providerCommand, "cat")
        XCTAssertEqual(reloaded.promptInstructions, "Be terse.")
        XCTAssertEqual(reloaded.retentionDays, 7)
        XCTAssertFalse(reloaded.showThroughputInMenuBar)
        XCTAssertEqual(reloaded.appearance, .dark)

        reloaded.resetPromptInstructions()
        XCTAssertEqual(try AppSettings(store: SettingsStore(database: database)).promptInstructions, Prompt.defaultInstructions)
    }

    /// The stored value can be edited outside the app; the pruning cutoff must stay in the past.
    func testRetentionIsClampedToTheStepperRangeWhenLoaded() throws {
        let database = try AppDatabase.inMemory()
        let store = SettingsStore(database: database)
        for (stored, loaded) in [("0", 1), ("-5", 1), ("366", 365), ("\(Int.max)", 365), ("1", 1), ("365", 365), ("x", 30)] {
            try store.set("history.retentionDays", stored)
            XCTAssertEqual(try AppSettings(store: store).retentionDays, loaded, stored)
        }
    }

    /// Whatever sets it, the value kept and stored stays in the range.
    func testRetentionIsClampedWhenSet() throws {
        let database = try AppDatabase.inMemory()
        let settings = try AppSettings(store: SettingsStore(database: database))
        for (set, kept) in [(0, 1), (-5, 1), (366, 365), (Int.min, 1), (Int.max, 365), (1, 1), (7, 7), (365, 365)] {
            settings.retentionDays = set
            XCTAssertEqual(settings.retentionDays, kept, "\(set)")
            XCTAssertEqual(try SettingsStore(database: database).string("history.retentionDays"), String(kept), "\(set) as stored")
        }
    }

    /// Custom is for writing a command of one's own, starting from the one in the field.
    func testChoosingCustomKeepsTheCommandAndShowsCustomUntilAPresetIsChosen() throws {
        let database = try AppDatabase.inMemory()
        let settings = try AppSettings(store: SettingsStore(database: database))
        let (first, second) = (ShellProvider.presets[0], ShellProvider.presets[1])
        XCTAssertEqual(settings.providerPreset, AppSettings.customPreset, "no command yet")

        settings.providerPreset = first.id
        XCTAssertEqual(settings.providerCommand, first.command)
        XCTAssertEqual(settings.providerPreset, first.id)

        settings.providerPreset = AppSettings.customPreset
        XCTAssertEqual(settings.providerPreset, AppSettings.customPreset, "the picker shows what was chosen")
        XCTAssertEqual(settings.providerCommand, first.command, "the command stays, to be edited")
        settings.providerCommand = first.command + " --verbose"
        XCTAssertEqual(settings.providerPreset, AppSettings.customPreset)
        settings.providerCommand = first.command
        XCTAssertEqual(settings.providerPreset, AppSettings.customPreset, "still Custom with a preset's command typed back")

        settings.providerPreset = second.id
        XCTAssertEqual(settings.providerCommand, second.command)
        XCTAssertEqual(settings.providerPreset, second.id)

        // A command edited without choosing Custom shows as Custom, and as the preset again
        // when it is the preset's.
        settings.providerCommand = "cat"
        XCTAssertEqual(settings.providerPreset, AppSettings.customPreset)
        settings.providerCommand = second.command
        XCTAssertEqual(settings.providerPreset, second.id)

        // Only the command is kept: at the next launch the picker shows whose it is.
        settings.providerPreset = AppSettings.customPreset
        XCTAssertEqual(try AppSettings(store: SettingsStore(database: database)).providerPreset, second.id)
    }

    func testACommandTheUserEditedStaysTheirs() throws {
        let database = try AppDatabase.inMemory()
        let edited = #"claude -p --model haiku --tools "" --output-format json --json-schema {schema}"#
        try SettingsStore(database: database).set("provider.command", edited)
        XCTAssertEqual(try AppSettings(store: SettingsStore(database: database)).providerCommand, edited)
    }
}
