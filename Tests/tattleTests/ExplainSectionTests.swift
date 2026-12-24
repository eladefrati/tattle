import AppKit
import SwiftUI
import XCTest
@testable import tattle

/// A provider that answers only when the test says so.
private final class HeldProvider: ExplainProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<String, Never>] = []
    private var asked = 0

    /// The calls made so far.
    var calls: Int { lock.withLock { asked } }

    func explain(_ prompt: String) async throws -> String {
        await withCheckedContinuation { continuation in
            lock.withLock {
                asked += 1
                waiting.append(continuation)
            }
        }
    }

    /// Answers every waiting call.
    func answer(_ purpose: String) {
        let calls = lock.withLock {
            defer { waiting = [] }
            return waiting
        }
        for call in calls { call.resume(returning: #"{"purpose":"\#(purpose)","risk":"low","confidence":"medium"}"#) }
    }
}

/// An explanation section in a window that is never shown, read and pressed through its
/// accessibility elements.
@MainActor
private final class HostedSection {
    private struct Page: View {
        var request: ExplainRequest
        let state: PanelState

        var body: some View { ExplainSection(request: request, whyHere: nil, state: state).frame(width: 432) }
    }

    private let host: NSHostingView<Page>
    private let window: NSWindow

    init(_ request: ExplainRequest, state: AppState) {
        // SwiftUI builds its accessibility elements only for an app that is being read.
        NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        host = NSHostingView(rootView: Page(request: request, state: state.panel))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 432, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
    }

    /// What the open detail asks about after a refresh.
    func refresh(_ request: ExplainRequest) { host.rootView.request = request }

    /// Takes the section off its window, as going back from the detail does.
    func close() {
        window.contentView = nil
        window.close()
    }

    private var elements: [AnyObject] { (host.accessibilityChildren() ?? []).map { $0 as AnyObject } }

    /// The texts on screen.
    var texts: [String] { elements.compactMap { $0.value(forKey: "accessibilityValue") as? String } }

    /// Nil when the section has no such button.
    func isEnabled(_ button: String) -> Bool? { element(button)?.isAccessibilityEnabled?() }

    func press(_ button: String) { _ = element(button)?.accessibilityPerformPress?() }

    private func element(_ button: String) -> AnyObject? { elements.first { $0.accessibilityLabel?() == button } }
}

/// The section as the panel draws it, driven by its own buttons.
@MainActor
final class ExplainSectionTests: XCTestCase {
    private var state: AppState!
    private var provider: HeldProvider!
    private let request = ExplainRequest(kind: .host, key: "a.example")

    override func setUpWithError() throws {
        state = try AppState(database: AppDatabase.inMemory(), socketTable: { [] })
        state.settings.providerCommand = "fake"
        provider = HeldProvider()
        state.explainer.makeProvider = { [provider] _ in provider! }
    }

    private func open(_ request: ExplainRequest) -> HostedSection {
        let section = HostedSection(request, state: state)
        addTeardownBlock { @MainActor in section.close() }
        return section
    }

    private func wait(for what: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("never: \(what)", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// A press sooner than this after the row's buttons changed does not count.
    private func waitOutADoubleClick() async throws {
        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))
    }

    /// A section with an unconfirmed answer kept, and a second call for it on its way.
    private func sectionAskingAgain() async throws -> HostedSection {
        let section = open(request)
        try await wait(for: "Explain", { section.isEnabled("Explain") == true })
        section.press("Explain")
        try await wait(for: "the first call", { provider.calls == 1 })
        provider.answer("first")
        try await wait(for: "Confirm", { section.isEnabled("Confirm") == true })
        try await waitOutADoubleClick()
        section.press("Ask again")
        try await wait(for: "the second call", { provider.calls == 2 })
        try await wait(for: "Ask again to wait for it", { section.isEnabled("Ask again") == false })
        return section
    }

    /// The answer Confirm would keep is the one being replaced.
    func testConfirmWaitsForTheAnswerAskedAgain() async throws {
        let section = try await sectionAskingAgain()
        XCTAssertEqual(section.isEnabled("Confirm"), false)
        provider.answer("second")
        try await wait(for: "the second answer", { section.texts.contains("second") })
        XCTAssertEqual(section.isEnabled("Confirm"), true)
    }

    /// Another open detail on the same key can confirm the answer while the model is asked
    /// again. The new one is then not kept, and the confirmed one shows.
    func testAnAnswerConfirmedElsewhereDuringTheCallIsShown() async throws {
        let section = try await sectionAskingAgain()
        let kept = try XCTUnwrap(try state.rules.rules().first)
        try state.rules.confirm(id: kept.id!)
        provider.answer("second")
        try await wait(for: "the confirmed answer", { section.texts.contains { $0.hasPrefix("Model answer, confirmed by you") } })
        XCTAssertTrue(section.texts.contains("first"))
        XCTAssertEqual(section.texts.filter { $0.contains("alreadyConfirmed") }, [])
    }

    /// Going back does not end the call, which is paid for. The page opened again waits for it
    /// and shows its answer, kept or not: a private address's is not.
    func testAPageOpenedAgainDuringACallWaitsForThatCall() async throws {
        for (index, key) in ["a.example", "192.168.1.5"].enumerated() {
            let request = ExplainRequest(kind: .host, key: key)
            let first = open(request)
            try await wait(for: "Explain", { first.isEnabled("Explain") == true })
            first.press("Explain")
            try await wait(for: "the call", { provider.calls == index + 1 })
            first.close()

            let second = open(request)
            try await wait(for: "Explain to wait for the call", { second.isEnabled("Explain") == false })
            second.press("Explain")
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(provider.calls, index + 1, "one call: \(key)")
            provider.answer("the answer")
            try await wait(for: "the answer on \(key)", { second.texts.contains("the answer") })
        }
    }

    /// Two programs of one name that nothing tells apart are not one item: each gets the answer
    /// to its own prompt.
    func testACallAboutCodeNothingIdentifiesIsNotShared() async throws {
        let sections = [open(ExplainRequest(kind: .process, key: "sh")), open(ExplainRequest(kind: .process, key: "sh"))]
        for (index, section) in sections.enumerated() {
            try await wait(for: "Explain", { section.isEnabled("Explain") == true })
            section.press("Explain")
            try await wait(for: "its own call", { provider.calls == index + 1 })
        }
        provider.answer("the answer")
        for section in sections { try await wait(for: "the answer", { section.texts.contains("the answer") }) }
    }

    /// A Network row is filed by name, so when `sh -c x` closes its connections and `sh -c y`
    /// opens one, the row holds other code, which nothing identifies either.
    func testAnAnswerAboutCodeNothingIdentifiesGoesWhenTheRowsProcessesAreOthers() async throws {
        func row(_ pids: Int32...) throws -> ExplainRequest {
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            let connections = pids.map { pid in
                LiveConnection(connection: Connection(
                    id: "\(pid)", proto: .tcp, pid: pid, uid: 501, localPort: 50000, remoteAddress: "203.0.113.5", remotePort: 443,
                    isIPv6: false, scope: .remote, tcpState: 4, firstSeen: now, lastSeen: now, ended: nil, preExisting: false, direction: .outbound),
                    owner: ConnectionOwner(processName: "sh"), isNew: false)
            }
            return try XCTUnwrap(NetworkSnapshot(connections: connections, takenAt: now).groups.first).explainRequest(gone: false)
        }
        let section = open(try row(100))
        try await wait(for: "Explain", { section.isEnabled("Explain") == true })
        section.press("Explain")
        try await wait(for: "the call", { provider.calls == 1 })
        provider.answer("about 100")
        try await wait(for: "the answer", { section.texts.contains("about 100") })

        section.refresh(try row(100, 200))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(section.texts.contains("about 100"), "its process is still there")

        section.refresh(try row(200))
        try await wait(for: "no answer", { section.texts.contains("No explanation yet.") })

        // The same while the model is answering.
        try await waitOutADoubleClick()
        section.press("Explain")
        try await wait(for: "the second call", { provider.calls == 2 })
        section.refresh(try row(300))
        try await Task.sleep(for: .milliseconds(100))
        provider.answer("about 200")
        try await wait(for: "the call to end", { section.isEnabled("Explain") == true || section.isEnabled("Ask again") == true })
        XCTAssertFalse(section.texts.contains("about 200"))
    }
}
