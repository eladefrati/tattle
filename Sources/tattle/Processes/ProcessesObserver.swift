import AppKit
import Foundation
import Observation

/// Reads the process table on demand and keeps the previous snapshot for CPU shares.
@MainActor @Observable
final class ProcessesObserver {
    private(set) var snapshot: ProcessSnapshot?
    private(set) var error: String?
    private(set) var isLoading = false
    private let signatures = SignatureCache()
    private var isContinuingReadings = false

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

    func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        let signatures = signatures
        let previous = snapshot
        let continuesPrevious = isContinuingReadings
        let result = await Task.detached(priority: .userInitiated) { () -> Result<ProcessSnapshot, Error> in
            do {
                let entries = try ProcessTable.read(signature: signatures.signature(of:at:))
                return .success(ProcessSnapshot.build(
                    entries: entries, previous: previous, continuesPrevious: continuesPrevious,
                    signature: signatures.signature(at:), executable: signatures.reading(of:at:),
                    runningApp: Self.runningAppBundle(pid:)))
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
