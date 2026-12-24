import AppKit
import Foundation
import Observation

/// Reads the process table on demand and keeps the previous snapshot for CPU shares.
@MainActor @Observable
final class ProcessesObserver {
    private(set) var snapshot: ProcessSnapshot?
    private(set) var error: String?
    /// The reading under way.
    private var reading: Task<Void, Never>?
    private let signatures = SignatureCache()
    private var isContinuingReadings = false
    private let entries: @Sendable ((Int32, String) -> SignatureCache.ProcessReading?) throws -> [ProcessEntry]
    private let now: @Sendable () -> Date

    /// `entries` lists every process, reading each one's executable with what it is given.
    /// `now` is the time a reading is dated with.
    init(entries: @escaping @Sendable ((Int32, String) -> SignatureCache.ProcessReading?) throws -> [ProcessEntry] = { try ProcessTable.read(reading: $0) },
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.entries = entries
        self.now = now
    }

    /// Said above the list while the last reading failed and the list is an older one.
    var staleNotice: String? { StaleNotice.text(for: "processes", from: snapshot?.takenAt, error: error) }

    /// Keeps the list current until the task is cancelled, for as long as it is on screen:
    /// memory moves, and CPU is a difference between readings. The first reading shows no CPU,
    /// since against the last one of an earlier run it would be an average over the gap, so the
    /// next follows after a second rather than a whole cycle.
    func keepCurrent() async {
        isContinuingReadings = false
        await refresh()
        try? await Task.sleep(for: .seconds(1))
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(3))
        }
    }

    /// Readings never overlap, so an older one cannot land after a newer one. A refresh asked
    /// for during a reading gets another after it: what it was asked for, a process that was
    /// quit, may have changed since that reading read the table. It waits that reading out
    /// in its own task, and gets none when that task was cancelled meanwhile: nobody waits
    /// for it then, as when the list it was for has closed.
    func refresh() async {
        if let underWay = reading {
            await underWay.value
            guard !Task.isCancelled else { return }
        }
        // The first that asked during that reading begins the next, and the others join it.
        let next = reading ?? Task {
            await read()
            reading = nil
        }
        reading = next
        await next.value
    }

    /// One reading. One that continues the last waits until a CPU share can be worked out
    /// over the time since it, so a reading made right after another does not blank them.
    /// The last one is dated after now once the clock has been set back: no share is worked
    /// out over that, so the reading waits for none.
    private func read() async {
        if isContinuingReadings, let last = snapshot?.takenAt {
            let since = now().timeIntervalSince(last)
            if since >= 0, since < ProcessSnapshot.shortestCPUGap {
                try? await Task.sleep(for: .seconds(ProcessSnapshot.shortestCPUGap - since))
            }
        }
        let (signatures, entries, now) = (signatures, entries, now)
        let previous = snapshot
        let continuesPrevious = isContinuingReadings
        let result = await Task.detached(priority: .userInitiated) { () -> Result<ProcessSnapshot, Error> in
            do {
                let entries = try entries(signatures.reading(of:at:))
                return .success(ProcessSnapshot.build(
                    entries: entries, previous: previous, continuesPrevious: continuesPrevious,
                    bundleSignature: signatures.signature(at:), runningApp: Self.runningAppBundle(pid:), takenAt: now()))
            } catch {
                return .failure(error)
            }
        }.value
        switch result {
        case .success(let snapshot):
            self.snapshot = snapshot
            isContinuingReadings = true
            error = nil
        case .failure(let failure):
            error = String(describing: failure)
            Log.app.error("process snapshot failed: \(failure, privacy: .public)")
        }
    }

    /// The bundle Launch Services opened a pid from; nil for anything that is not an app.
    nonisolated private static func runningAppBundle(pid: Int32) -> String? {
        NSRunningApplication(processIdentifier: pid)?.bundleURL?.path
    }
}
