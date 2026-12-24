import AppKit
import SwiftUI
import XCTest
@testable import tattle

/// A connection's page and its First contact row as the panel draws them, in a window that is
/// never shown, read through their accessibility elements.
@MainActor
final class ConnectionDetailTests: XCTestCase {
    private func texts(of live: LiveConnection) async throws -> [String] {
        let state = try AppState(database: AppDatabase.inMemory(), socketTable: { [] })
        return try await texts(of: ConnectionDetail(live: live, state: state.panel), showing: live.title)
    }

    /// The texts of `view`, once `shown` is among them.
    private func texts(of view: some View, showing shown: String) async throws -> [String] {
        // SwiftUI builds its accessibility elements only for an app that is being read.
        NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        let host = NSHostingView(rootView: view.environment(PanelRouter()).frame(width: 432, height: 560))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 432, height: 560), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer {
            window.contentView = nil
            window.close()
        }
        func texts(under element: AnyObject) -> [String] {
            let own = element.value(forKey: "accessibilityValue") as? String
            return (own.map { [$0] } ?? []) + (element.accessibilityChildren?() ?? []).flatMap { texts(under: $0 as AnyObject) }
        }
        let deadline = Date().addingTimeInterval(5)
        while true {
            let texts = texts(under: host)
            if texts.contains(where: { $0.contains(shown) }) || Date() >= deadline { return texts }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// A name that came only from a DNS reply is a guess about the address, so it is marked
    /// beside the page's title as it is in the list (ADR-0001 decision 2).
    func testANameFromDNSIsMarkedBesideTheTitle() async throws {
        let opened = Date(timeIntervalSince1970: 1_700_000_000)
        let connection = Connection(id: "1", proto: .tcp, pid: 700, uid: 501, localPort: 50000, remoteAddress: "203.0.113.5", remotePort: 443, isIPv6: false,
                                    scope: .remote, tcpState: SocketEntry.tcpEstablished, firstSeen: opened, lastSeen: opened, ended: nil, preExisting: false)
        func live(_ source: NameSource) -> LiveConnection {
            LiveConnection(connection: connection, owner: ConnectionOwner(processName: "tool"), isNew: false,
                           outcome: .named(ConnectionName(name: "example.com", source: source, kind: .destination)))
        }
        let guessed = try await texts(of: live(.dns))
        XCTAssertTrue(guessed.contains("example.com"), "\(guessed)")
        XCTAssertTrue(guessed.contains("from DNS"), "\(guessed)")

        let stated = try await texts(of: live(.sni))
        XCTAssertTrue(stated.contains("example.com"), "\(stated)")
        XCTAssertFalse(stated.contains("from DNS"), "the connection's own word for its name")
    }

    /// A First contact row is headed by the name too, so it carries the same mark.
    func testANameFromDNSIsMarkedOnAFirstContactRow() async throws {
        let opened = Date(timeIntervalSince1970: 1_700_000_000)
        let connection = Connection(id: "1", proto: .tcp, pid: 700, uid: 501, localPort: 50000, remoteAddress: "203.0.113.5", remotePort: 443, isIPv6: false,
                                    scope: .remote, tcpState: SocketEntry.tcpEstablished, firstSeen: opened, lastSeen: opened, ended: nil, preExisting: false,
                                    direction: .outbound)
        let state = try AppState(database: AppDatabase.inMemory(), socketTable: { [] })
        func row(_ source: NameSource) async throws -> [String] {
            let live = LiveConnection(connection: connection, owner: ConnectionOwner(processName: "tool"), isNew: true,
                                      outcome: .named(ConnectionName(name: "example.com", source: source, kind: .destination)))
            return try await texts(of: FirstContactRow(live: live, now: opened, state: state.panel), showing: "example.com")
        }
        let guessed = try await row(.dns)
        XCTAssertTrue(guessed.contains { $0.contains("tool to example.com") }, "\(guessed)")
        XCTAssertTrue(guessed.contains("from DNS"), "\(guessed)")

        let stated = try await row(.sni)
        XCTAssertTrue(stated.contains { $0.contains("tool to example.com") }, "\(stated)")
        XCTAssertFalse(stated.contains("from DNS"), "the connection's own word for its name")
    }
}
