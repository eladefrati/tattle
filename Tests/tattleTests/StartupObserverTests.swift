import XCTest
import os
@testable import tattle

final class StartupObserverTests: XCTestCase {
    /// A refresh asked for during a reading, as after Load, Unload or Remove, wants what is
    /// there by then, so one more reading follows, and the older one's list is not the one left
    /// on screen. The list reads as loading until the last of them is in.
    @MainActor func testARefreshAskedForDuringAReadingReadsAgainAfterIt() async throws {
        let reads = OSAllocatedUnfairLock(initialState: (begun: 0, running: 0, most: 0))
        let release = [DispatchSemaphore(value: 0), DispatchSemaphore(value: 0)]
        let observer = StartupObserver(read: { _ in
            let read = reads.withLock {
                $0 = ($0.begun + 1, $0.running + 1, max($0.most, $0.running + 1))
                return $0.begun
            }
            if read <= release.count { release[read - 1].wait() }
            reads.withLock { $0.running -= 1 }
            return StartupSnapshot(items: [], appleCount: read)
        })
        // Lets a reading that nothing below released end, so that a failure cannot hang.
        defer { release.forEach { $0.signal() } }

        let first = Task { await observer.refresh() }
        while reads.withLock({ $0.begun }) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(observer.isLoading)
        let later = [Task { await observer.refresh() }, Task { await observer.refresh() }]
        try await Task.sleep(for: .milliseconds(300))
        release[0].signal()
        await first.value
        XCTAssertEqual(observer.snapshot?.appleCount, 1)
        XCTAssertTrue(observer.isLoading, "another reading follows")
        release[1].signal()
        for refresh in later { await refresh.value }
        XCTAssertEqual(reads.withLock { $0.begun }, 2, "one reading answers both")
        XCTAssertEqual(reads.withLock { $0.most }, 1, "one reading at a time")
        XCTAssertEqual(observer.snapshot?.appleCount, 2, "what was read last")
        XCTAssertFalse(observer.isLoading)

        await observer.refresh()
        XCTAssertEqual(observer.snapshot?.appleCount, 3, "a refresh asked for later reads again")
    }
}
