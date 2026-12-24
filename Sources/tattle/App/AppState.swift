import AppKit
import Observation

/// Everything that lives for the whole run: the database and what is built on it.
@MainActor @Observable
final class AppState {
    let sampler = ResourceSampler()
    let startup = StartupObserver()
    let ports = PortsObserver()
    let processes = ProcessesObserver()
    let network: NetworkObserver
    let settings: AppSettings
    let rules: RuleStore
    let connections: ConnectionStore
    let explainer: Explainer

    /// Whether the panel is on screen. MenuBarExtra keeps the panel's views alive when it
    /// closes, so what they do while open follows this rather than their lifetime. True
    /// until the first close: nothing reads it before the panel first opens.
    var panelIsShowing = true {
        didSet {
            guard !panelIsShowing else { return }
            heldSample = sampler.sample
            heldNetworkSnapshot = network.snapshot
            heldNetworkStaleNotice = network.staleNotice
        }
    }
    @ObservationIgnored private var heldSample = ResourceSample.zero
    @ObservationIgnored private var heldNetworkSnapshot: NetworkSnapshot?
    @ObservationIgnored private var heldNetworkStaleNotice: String?
    /// Deletes expired unconfirmed answers while the app runs, which can be weeks: a lookup
    /// ignores one, but until it is deleted its text stays in the database.
    private let pruning: Task<Void, Never>
    private let database: AppDatabase

    /// The sampler and the network readings keep running with the panel closed, for the menu
    /// bar label and the history. The panel reads them through these, which do not touch the
    /// sources while it is closed, so a new reading leaves its views nothing to update for.
    var panelSample: ResourceSample { panelIsShowing ? sampler.sample : heldSample }
    var panelNetworkSnapshot: NetworkSnapshot? { panelIsShowing ? network.snapshot : heldNetworkSnapshot }
    var panelNetworkStaleNotice: String? { panelIsShowing ? network.staleNotice : heldNetworkStaleNotice }

    init(
        database: AppDatabase, socketTable: @escaping @Sendable () throws -> [SocketEntry] = { try SocketTable.read() },
        pruneInterval: Duration = .seconds(3600)
    ) throws {
        self.database = database
        rules = try RuleStore(database: database)
        connections = ConnectionStore(database: database)
        settings = try AppSettings(store: SettingsStore(database: database))
        explainer = Explainer(store: rules, settings: settings)
        network = NetworkObserver(store: connections, rules: rules, settings: settings, socketTable: socketTable)
        if let resources = Bundle.main.resourceURL {
            SeedLoader(rules: rules).load(from: resources.appending(path: "knowledge"))
        }
        let pruned = try rules.pruneExpired()
        if pruned > 0 {
            Log.app.info("pruned \(pruned) expired unconfirmed LLM rules")
        }
        pruning = Self.pruning(every: pruneInterval, prune: { [rules] in try rules.pruneExpired() }) {
            Log.app.error("pruning expired LLM rules failed: \($0, privacy: .public)")
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(appWillTerminate), name: NSApplication.willTerminateNotification, object: nil)
    }

    deinit { pruning.cancel() }

    /// Prunes every `interval` until cancelled: `prune` returns how many answers went, and
    /// `failed` takes the failure of one that could not be made. One that fails once the task
    /// is cancelled is not a failure: the database is closed at quit, under a prune that has
    /// passed its cancel check.
    nonisolated static func pruning(
        every interval: Duration, prune: @escaping @Sendable () throws -> Int, failed: @escaping @Sendable (Error) -> Void
    ) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            while true {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                do {
                    let pruned = try prune()
                    if pruned > 0 { Log.app.info("pruned \(pruned) expired unconfirmed LLM rules") }
                } catch {
                    guard !Task.isCancelled else { return }
                    failed(error)
                }
            }
        }
    }

    /// AppKit posts this on the main thread and exits once it returns. What writes to the
    /// database stops first.
    @objc private func appWillTerminate() {
        network.stop()
        pruning.cancel()
        do {
            try database.close()
        } catch {
            Log.app.error("closing the database at quit failed: \(error, privacy: .public)")
        }
    }
}
