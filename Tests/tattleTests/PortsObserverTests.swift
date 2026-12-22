import XCTest
import os
@testable import tattle

final class PortsObserverTests: XCTestCase {
    /// /etc/services is read once, and off the main actor: parsing it held the panel at the
    /// first Ports refresh.
    @MainActor func testServiceNamesAreReadOnceOffTheMainActor() async {
        let reads = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let observer = PortsObserver(loadServices: {
            reads.withLock { $0.append(Thread.isMainThread) }
            return .empty
        })
        await observer.refresh()
        await observer.refresh()
        XCTAssertEqual(reads.withLock { $0 }, [false], "one read, not on the main thread")
    }

    /// A refresh asked for while another runs, as closing and opening the panel does, starts no
    /// second sweep beside it.
    @MainActor func testRefreshesDoNotOverlap() async {
        let sweeps = OSAllocatedUnfairLock(initialState: (running: 0, most: 0, loads: 0))
        let observer = PortsObserver(loadServices: {
            sweeps.withLock { $0 = ($0.running + 1, max($0.most, $0.running + 1), $0.loads + 1) }
            usleep(300_000)
            sweeps.withLock { $0.running -= 1 }
            return .empty
        })
        async let first: Void = observer.refresh()
        async let second: Void = observer.refresh()
        _ = await (first, second)
        XCTAssertEqual(sweeps.withLock { $0.most }, 1, "one sweep at a time")
        XCTAssertEqual(sweeps.withLock { $0.loads }, 1, "/etc/services is read once")
    }

    /// A refresh asked for during a sweep, as after a Quit, wants what is there by then, so one
    /// more sweep follows, and the older one's list is not the one left on screen.
    @MainActor func testARefreshAskedForDuringASweepReadsAgainAfterIt() async throws {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let release = DispatchSemaphore(value: 0)
        let observer = PortsObserver(loadServices: { .empty }, socketTable: {
            let read = reads.withLock { $0 += 1; return $0 }
            if read == 1 { release.wait() }
            return [SocketEntry(proto: .tcp, isIPv6: false, localAddress: "127.0.0.1", localPort: UInt16(8000 + read), remoteAddress: "0.0.0.0",
                                remotePort: 0, tcpState: SocketEntry.tcpListen, pid: getpid(), effectivePid: 0, uid: getuid())]
        })
        let first = Task { await observer.refresh() }
        while reads.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let later = [Task { await observer.refresh() }, Task { await observer.refresh() }]
        try await Task.sleep(for: .milliseconds(300))
        release.signal()
        await first.value
        for refresh in later { await refresh.value }
        XCTAssertEqual(reads.withLock { $0 }, 2, "one sweep answers both")
        XCTAssertEqual(observer.snapshot?.items.map(\.port), [8002], "what was read last")
    }

    /// A failed reading leaves the last list on screen, which says it is an older one until a
    /// reading succeeds. With no list yet, the tab shows the error alone.
    @MainActor func testAListLeftByAFailedReadingSaysItIsAnOlderOne() async throws {
        let fails = OSAllocatedUnfairLock(initialState: true)
        let observer = PortsObserver(loadServices: { .empty }, socketTable: { [] }, processes: {
            if fails.withLock({ $0 }) { throw ProcessTable.ReadError.sysctl(errno: ENOMEM) }
            return []
        })
        await observer.refresh()
        XCTAssertNotNil(observer.error)
        XCTAssertNil(observer.staleNotice, "no list to speak of")

        fails.withLock { $0 = false }
        await observer.refresh()
        let read = try XCTUnwrap(observer.snapshot?.takenAt)
        XCTAssertNil(observer.staleNotice)

        fails.withLock { $0 = true }
        await observer.refresh()
        XCTAssertEqual(observer.snapshot?.takenAt, read, "the older list stays")
        let time = read.formatted(date: .omitted, time: .standard)
        XCTAssertEqual(observer.staleNotice,
                       "The ports could not be read, so this list is from \(time). The process table could not be read: Cannot allocate memory.")
        XCTAssertEqual(StaleNotice.text(for: "processes", from: read, error: "Why."), "The processes could not be read, so this list is from \(time). Why.")

        fails.withLock { $0 = false }
        await observer.refresh()
        XCTAssertNil(observer.staleNotice)
    }
}
