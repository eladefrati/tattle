import Observation
import os
import XCTest
@testable import tattle

@MainActor
final class PanelVisibilityTests: XCTestCase {
    private final class Flag: @unchecked Sendable { var isSet = false }

    /// Tracks the way a SwiftUI body does: the flag is set when something read in `read` changes.
    private func watching(_ read: () -> Void) -> Flag {
        let changed = Flag()
        withObservationTracking(read, onChange: { changed.isSet = true })
        return changed
    }

    private func nextSample(of sampler: ResourceSampler) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            withObservationTracking({ _ = sampler.sample }, onChange: { continuation.resume() })
        }
    }

    func testNetworkReadingsDoNotReachAClosedPanel() async throws {
        let state = try AppState(database: try AppDatabase.inMemory(), socketTable: { [] })
        await state.network.poll()
        let first = try XCTUnwrap(state.network.snapshot?.takenAt)
        XCTAssertEqual(state.panel.networkSnapshot?.takenAt, first, "an open panel sees the latest reading")

        state.panel.isShowing = false
        let changed = watching { _ = state.panel.networkSnapshot }
        await state.network.poll()
        let later = try XCTUnwrap(state.network.snapshot?.takenAt)
        XCTAssertFalse(changed.isSet, "a reading must not redraw a closed panel")
        XCTAssertEqual(state.panel.networkSnapshot?.takenAt, first)
        XCTAssertGreaterThan(later, first, "the readings themselves go on")

        state.panel.isShowing = true
        XCTAssertTrue(changed.isSet, "opening redraws")
        XCTAssertEqual(state.panel.networkSnapshot?.takenAt, later, "and shows the latest reading")
    }

    func testAFailedNetworkReadingDoesNotReachAClosedPanel() async throws {
        let fails = OSAllocatedUnfairLock(initialState: false)
        let state = try AppState(database: try AppDatabase.inMemory(), socketTable: {
            if fails.withLock({ $0 }) { throw SocketTable.ReadError.sysctl(name: "net.inet.tcp.pcblist_n", errno: ENOMEM) }
            return []
        })
        await state.network.poll()
        state.panel.isShowing = false
        let changed = watching { _ = state.panel.networkStaleNotice }
        fails.withLock { $0 = true }
        await state.network.poll()
        XCTAssertFalse(changed.isSet, "a reading must not redraw a closed panel")
        XCTAssertNil(state.panel.networkStaleNotice)

        state.panel.isShowing = true
        XCTAssertNotNil(state.panel.networkStaleNotice)
        XCTAssertEqual(state.panel.networkStaleNotice, state.network.staleNotice)
    }

    func testAHistoryThatCannotBeSavedDoesNotReachAClosedPanel() async throws {
        let database = try AppDatabase.inMemory()
        let socket = SocketEntry(proto: .tcp, isIPv6: false, localAddress: "192.0.2.1", localPort: 50000, remoteAddress: "203.0.113.5", remotePort: 443,
                                 tcpState: SocketEntry.tcpEstablished, pid: 9_000_181, effectivePid: 0, uid: 501)
        let state = try AppState(database: database, socketTable: { [socket] })
        state.panel.isShowing = false
        let changed = watching { _ = state.panel.networkHistoryNotice }
        try await database.writer.write { try $0.execute(sql: "DROP TABLE connection") }
        await state.network.poll()
        XCTAssertFalse(changed.isSet, "a reading must not redraw a closed panel")
        XCTAssertNil(state.panel.networkHistoryNotice)

        state.panel.isShowing = true
        XCTAssertNotNil(state.panel.networkHistoryNotice)
        XCTAssertEqual(state.panel.networkHistoryNotice, state.network.historyNotice)
    }

    func testSamplesDoNotReachAClosedPanel() async throws {
        let state = try AppState(database: try AppDatabase.inMemory())
        let sampler = state.sampler
        sampler.start(every: .milliseconds(5))
        defer { sampler.stop() }
        await nextSample(of: sampler)
        await nextSample(of: sampler)
        XCTAssertEqual(state.panel.sample, sampler.sample, "an open panel sees the latest sample")

        state.panel.isShowing = false
        let held = state.panel.sample
        let changed = watching { _ = state.panel.sample }
        await nextSample(of: sampler)
        await nextSample(of: sampler)
        XCTAssertFalse(changed.isSet, "a sample must not redraw a closed panel")
        XCTAssertEqual(state.panel.sample, held)

        state.panel.isShowing = true
        XCTAssertTrue(changed.isSet, "opening redraws")
        XCTAssertEqual(state.panel.sample, sampler.sample, "and shows the latest sample")
    }
}
