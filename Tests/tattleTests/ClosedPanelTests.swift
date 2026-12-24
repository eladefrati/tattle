import AppKit
import os
import SwiftUI
import XCTest
@testable import tattle

/// The panel's views, each in a window that is never shown, with every source they show
/// changing under them: open, a view is drawn again for what it shows; closed, none is.
/// What a view does for itself, as when an answer it asked for comes, is not looked at. SwiftUI lays a hosting view out again whenever a body in it ran, whether or not
/// what it draws came out the same, so a layout tells of a read that the texts would not.
@MainActor
final class ClosedPanelTests: XCTestCase {
    private final class Host: NSHostingView<AnyView> {
        private(set) var layouts = 0

        override func layout() {
            layouts += 1
            super.layout()
        }
    }

    private struct Change {
        let name: String
        /// The views that show what changes.
        let shownBy: Set<String>
        let make: @MainActor () async throws -> Void
    }

    private let opened = Date(timeIntervalSince1970: 1_700_000_000)
    private var hosts: [String: Host] = [:]

    private func host(_ name: String, _ view: some View) {
        let size = NSRect(x: 0, y: 0, width: 480, height: 636)
        let host = Host(rootView: AnyView(view.environment(PanelRouter())))
        let window = NSWindow(contentRect: size, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        hosts[name] = host
        addTeardownBlock { @MainActor in
            window.contentView = nil
            window.close()
        }
    }

    private func wait(for what: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("never: \(what)", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Picks a tab of a hosted panel by its button.
    private func press(_ tab: String, in name: String) throws {
        func button(under element: AnyObject) -> AnyObject? {
            if element.accessibilityLabel?() == tab, element.accessibilityRole?() == .button { return element }
            return (element.accessibilityChildren?() ?? []).lazy.compactMap { button(under: $0 as AnyObject) }.first
        }
        let found = try XCTUnwrap(button(under: try XCTUnwrap(hosts[name])), tab)
        XCTAssertEqual(found.accessibilityPerformPress?(), true, tab)
    }

    /// Waits until no view has been drawn for a while.
    private func settle() async throws {
        var last: [String: Int] = [:]
        var quietSince = Date()
        try await wait(for: "the views to settle") {
            let now = hosts.mapValues(\.layouts)
            if now != last { (last, quietSince) = (now, Date()) }
            return Date().timeIntervalSince(quietSince) > 0.15
        }
    }

    /// The views drawn again since `before`.
    private func drawn(since before: [String: Int]) -> Set<String> {
        Set(hosts.filter { $0.value.layouts > before[$0.key]! }.keys)
    }

    func testNoReadingDrawsAClosedPanelAgain() async throws {
        let database = try AppDatabase.inMemory()
        let rules = try RuleStore(database: database)
        let settings = try AppSettings(store: SettingsStore(database: database))
        let sampler = ResourceSampler()
        let sockets = OSAllocatedUnfairLock(initialState: 1)
        let report = OSAllocatedUnfairLock<(@Sendable (Sniffer.Status) -> Void)?>(initialState: nil)
        let network = NetworkObserver(
            store: ConnectionStore(database: database), rules: rules, settings: settings,
            socketTable: {
                (0..<sockets.withLock { $0 }).map {
                    SocketEntry(proto: .tcp, isIPv6: false, localAddress: "192.0.2.1", localPort: UInt16(50000 + $0), remoteAddress: "203.0.113.5", remotePort: 443,
                                tcpState: SocketEntry.tcpEstablished, pid: 700, effectivePid: 0, uid: 501)
                }
            },
            processRecords: { nil },
            // Its own capture opens nothing and reports nowhere; the test reports in its place.
            sniffer: { _, onStatus in
                report.withLock { $0 = onStatus }
                return Sniffer(open: { _ in throw CaptureError.noInterface }, host: Sniffer.Host(primaryInterface: { nil }), onEvents: { _ in }, onStatus: { _ in })
            })
        let process = ProcessEntry(pid: 700, parentPid: 1, uid: 501, name: "tool", path: "/x/tool", arguments: ["tool"], started: opened)
        let listener = SocketEntry(proto: .tcp, isIPv6: false, localAddress: "127.0.0.1", localPort: 5432, remoteAddress: "0.0.0.0", remotePort: 0,
                                   tcpState: SocketEntry.tcpListen, pid: 700, effectivePid: 0, uid: 501)
        let processes = ProcessesObserver(entries: { _ in [process] })
        let ports = PortsObserver(loadServices: { .empty }, socketTable: { [listener] }, processes: { [process] })
        let item = StartupItem(id: "/x/tool.plist", label: "tool", group: .userAgents, name: "tool", state: .notLoaded, isLoginItem: false)
        let starts = OSAllocatedUnfairLock(initialState: Int32(0))
        let startup = StartupObserver(read: { _ in
            var item = item
            item.state = .running(pid: starts.withLock { $0 += 1; return $0 })
            return StartupSnapshot(items: [item], appleCount: 0)
        })
        let state = PanelState(sampler: sampler, network: network, processes: processes, ports: ports, startup: startup,
                               settings: settings, rules: rules, explainer: Explainer(store: rules, settings: settings))
        network.start(every: .seconds(3600))
        defer {
            network.stop()
            sampler.stop()
        }

        await processes.refresh()
        await ports.refresh()
        await startup.refresh()
        try await wait(for: "the first connection") { network.snapshot?.connections.isEmpty == false }
        let connections = try XCTUnwrap(network.snapshot)
        let running = try XCTUnwrap(processes.snapshot)
        // SwiftUI builds its accessibility elements only for an app that is being read.
        NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        let panels = Set(PanelView.Tab.allCases.map { "panel on \($0.rawValue)" })
        for tab in PanelView.Tab.allCases {
            host("panel on \(tab.rawValue)", PanelView(state: state))
            try press(tab.rawValue, in: "panel on \(tab.rawValue)")
        }
        host("network", NetworkTab(state: state))
        host("connection group", ConnectionGroupDetail(group: try XCTUnwrap(connections.groups.first), state: state))
        host("connection", ConnectionDetail(live: try XCTUnwrap(connections.connections.first), state: state))
        host("packet access", PacketAccessView(state: state))
        host("processes", ProcessesTab(state: state))
        host("process group", ProcessGroupDetail(group: try XCTUnwrap(running.groups.first), state: state))
        host("process", ProcessDetail(item: try XCTUnwrap(running.items.first), state: state))
        host("ports", PortsTab(state: state))
        host("port", PortDetail(item: try XCTUnwrap(ports.snapshot?.items.first), state: state))
        host("startup", StartupTab(state: state))
        host("startup item", StartupDetail(item: item, state: state))

        var captures = 0
        let changes = [
            Change(name: "a sample", shownBy: panels) {
                let before = sampler.sample
                sampler.start(every: .milliseconds(5))
                try await self.wait(for: "a sample") { sampler.sample != before }
                sampler.stop()
            },
            Change(name: "a connection", shownBy: panels.union(["network", "connection group", "connection"])) {
                sockets.withLock { $0 += 1 }
                await network.poll()
                XCTAssertEqual(network.snapshot?.connections.count, sockets.withLock { $0 })
            },
            Change(name: "the capture's status", shownBy: ["panel on Network", "packet access"]) {
                captures += 1
                let status = Sniffer.Status.capturing(interface: "en\(captures)")
                report.withLock { $0 }?(status)
                try await self.wait(for: "the status") { network.captureStatus == status }
            },
            // Fails before any dialog: the test runner has no broker in its bundle.
            Change(name: "a failed install", shownBy: ["panel on Network", "network", "packet access"]) {
                let installed = await network.installBroker()
                XCTAssertFalse(installed)
            },
            Change(name: "a reading of the processes", shownBy: ["panel on Processes", "processes", "process group", "process"]) { await processes.refresh() },
            Change(name: "a sweep of the ports", shownBy: ["panel on Ports", "ports", "port"]) { await ports.refresh() },
            Change(name: "a reading of the startup items", shownBy: ["panel on Startup", "startup", "startup item"]) { await startup.refresh() },
            Change(name: "the provider", shownBy: ["connection group", "connection", "process group", "process", "port", "startup item"]) {
                settings.providerCommand = settings.providerCommand.isEmpty ? "fake" : ""
            },
        ]

        // The tabs just pressed slide first, so that what is counted is each change's own.
        try await settle()
        for change in changes {
            let before = hosts.mapValues(\.layouts)
            try await change.make()
            try await wait(for: "\(change.name) in \(change.shownBy.subtracting(drawn(since: before)).sorted())") { change.shownBy.isSubset(of: drawn(since: before)) }
        }

        state.isShowing = false
        try await settle()
        for change in changes {
            let before = hosts.mapValues(\.layouts)
            try await change.make()
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(drawn(since: before).sorted(), [], "\(change.name) drew a closed panel again")
        }

        let before = hosts.mapValues(\.layouts)
        state.isShowing = true
        try await wait(for: "every view on opening") { drawn(since: before).count == hosts.count }
    }
}
