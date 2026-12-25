import AppKit

/// Everything that lives for the whole run: the database and what is built on it.
@MainActor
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
    /// All the panel's views are given of the above.
    let panel: PanelState

    /// Deletes expired unconfirmed answers while the app runs, which can be weeks: a lookup
    /// ignores one, but until it is deleted its text stays in the database.
    private let pruning: Task<Void, Never>
    private let database: AppDatabase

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
        panel = PanelState(sampler: sampler, network: network, processes: processes, ports: ports, startup: startup,
                           settings: settings, rules: rules, explainer: explainer)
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
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(macWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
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

    /// Posted on the main thread, and macOS waits for it to return: what is held for history is
    /// in the file before a sleep the app may not wake from.
    @objc private func macWillSleep() {
        network.writeHistory()
    }

    /// AppKit posts this on the main thread and exits once it returns. What writes to the
    /// database stops first, the Network observer once it has written what it held.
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
