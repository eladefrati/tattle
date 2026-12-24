import AppKit
import SwiftUI
import XCTest
@testable import tattle

/// A page in a window that is never shown: the width it takes when offered the panel's, and
/// its buttons through their accessibility elements.
@MainActor
private final class HostedPage<Page: View> {
    private let controller: NSHostingController<Page>
    private let window: NSWindow

    init(_ page: Page) {
        // SwiftUI builds its accessibility elements only for an app that is being read.
        NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        controller = NSHostingController(rootView: page)
        let frame = NSRect(origin: .zero, size: DetailPageWidthTests.panel)
        window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        controller.view.frame = frame
        window.contentView = controller.view
        controller.view.layoutSubtreeIfNeeded()
    }

    func close() {
        window.contentView = nil
        window.close()
    }

    /// The width the page takes in a panel of the panel's size.
    var width: CGFloat { controller.sizeThatFits(in: DetailPageWidthTests.panel).width }

    func hasButton(_ label: String) -> Bool { button(label, under: controller.view) != nil }

    func press(_ label: String) { _ = button(label, under: controller.view)?.accessibilityPerformPress?() }

    private func button(_ label: String, under element: AnyObject) -> AnyObject? {
        if element.accessibilityLabel?() == label, element.accessibilityRole?() == .button { return element }
        for child in element.accessibilityChildren?() ?? [] {
            if let found = button(label, under: child as AnyObject) { return found }
        }
        return nil
    }
}

/// A detail page keeps to the panel's width whatever its item is called: a process can set
/// itself a title of any length, and the buttons that name it are cut in the middle, as the
/// title above them is.
@MainActor
final class DetailPageWidthTests: XCTestCase {
    /// The panel's size (`PanelView`).
    static let panel = NSSize(width: 480, height: 636)

    private let title = "worker: " + (1...13).map { "queue-\($0) idle" }.joined(separator: ", ")

    private func open<Page: View>(_ page: Page) -> HostedPage<Page> {
        let hosted = HostedPage(page)
        addTeardownBlock { @MainActor in hosted.close() }
        return hosted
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

    /// Starts `/bin/sleep` under `name`, as a process that set itself a title is listed, and
    /// ends it with the test.
    private func startSleep(named name: String) throws -> pid_t {
        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(name), strdup("120"), nil]
        defer { argv.forEach { free($0) } }
        let result = posix_spawn(&pid, "/bin/sleep", nil, nil, argv, environ)
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EINVAL) }
        addTeardownBlock {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
        }
        return pid
    }

    func testAProcessWithALongTitleKeepsItsPageToThePanelsWidth() async throws {
        XCTAssertGreaterThan(title.count, 150)
        let pid = try startSleep(named: title)
        let state = try AppState(database: AppDatabase.inMemory(), socketTable: { [] })
        await state.processes.refresh()
        let item = try XCTUnwrap(state.processes.snapshot?.item(pid: pid))
        XCTAssertEqual(item.name, title)

        let page = open(ProcessDetail(item: item, state: state.panel).environment(PanelRouter()))
        try await wait(for: "Quit", { page.hasButton("Quit \(title)") })
        XCTAssertLessThanOrEqual(page.width, Self.panel.width, "with Quit")

        page.press("Force Quit\u{2026}")
        try await wait(for: "Force Quit", { page.hasButton("Force Quit \(title)") })
        XCTAssertLessThanOrEqual(page.width, Self.panel.width, "with Force Quit")
    }

    func testAListenerWithALongTitleKeepsItsPageToThePanelsWidth() async throws {
        let state = try AppState(database: AppDatabase.inMemory(), socketTable: { [] })
        let socket = SocketEntry(proto: .tcp, isIPv6: false, localAddress: "127.0.0.1", localPort: 5432, remoteAddress: "0.0.0.0", remotePort: 0,
                                 tcpState: SocketEntry.tcpListen, pid: 700, effectivePid: 0, uid: getuid())
        let process = ProcessEntry(pid: 700, parentPid: 1, uid: getuid(), name: title, path: "/x/server", arguments: [title], started: .distantPast)
        let item = try XCTUnwrap(PortsSnapshot.build(entries: [socket], services: .empty, processes: { _ in process }, signature: { _ in nil }).items.first)
        XCTAssertEqual(item.processName, title)

        let page = open(PortDetail(item: item, state: state.panel).environment(PanelRouter()))
        try await wait(for: "Quit", { page.hasButton("Quit \(title)") })
        XCTAssertLessThanOrEqual(page.width, Self.panel.width)
    }
}
