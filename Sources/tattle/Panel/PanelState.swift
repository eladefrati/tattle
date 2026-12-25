import Foundation
import Observation

/// What the panel's views are given: the readings they show and the actions they take.
/// MenuBarExtra keeps the panel's views alive when it closes, while the sampler and the network
/// readings go on for the menu bar label and the history, and a reading already asked for still
/// lands. While the panel is closed every reading here is the one it closed on and touches no
/// source, so a new one leaves the views nothing to update for. The sources are private: a view
/// has no other way to them, and what a view needs next is added here, held like the rest.
@MainActor @Observable
final class PanelState {
    private let sampler: ResourceSampler
    private let network: NetworkObserver
    private let processes: ProcessesObserver
    private let ports: PortsObserver
    private let startup: StartupObserver
    private let settings: AppSettings
    private let explainer: Explainer
    /// Not a reading: nothing in it is observed.
    let rules: RuleStore

    /// Every reading, as it was at one moment.
    private struct Readings {
        let sample: ResourceSample
        let networkSnapshot: NetworkSnapshot?
        let networkStaleNotice: String?
        let networkError: String?
        let networkHistoryNotice: String?
        let captureStatus: Sniffer.Status
        let broker: CaptureBroker.Status
        let accessBusy: Bool
        let accessError: String?
        let processesSnapshot: ProcessSnapshot?
        let processesStaleNotice: String?
        let processesError: String?
        let portsSnapshot: PortsSnapshot?
        let portsStaleNotice: String?
        let portsError: String?
        let startupSnapshot: StartupSnapshot?
        let startupIsLoading: Bool
        let isProviderConfigured: Bool
    }

    /// The readings the panel closed on; nil while it is on screen.
    private var held: Readings?

    init(sampler: ResourceSampler, network: NetworkObserver, processes: ProcessesObserver, ports: PortsObserver, startup: StartupObserver,
         settings: AppSettings, rules: RuleStore, explainer: Explainer) {
        self.sampler = sampler
        self.network = network
        self.processes = processes
        self.ports = ports
        self.startup = startup
        self.settings = settings
        self.rules = rules
        self.explainer = explainer
    }

    /// Whether the panel is on screen, which what its views do while open follows. True until
    /// the first close: nothing reads it before the panel first opens.
    var isShowing: Bool {
        get { held == nil }
        set {
            guard newValue != isShowing else { return }
            held = newValue ? nil : Readings(
                sample: sample, networkSnapshot: networkSnapshot, networkStaleNotice: networkStaleNotice, networkError: networkError,
                networkHistoryNotice: networkHistoryNotice,
                captureStatus: captureStatus, broker: broker, accessBusy: accessBusy, accessError: accessError,
                processesSnapshot: processesSnapshot, processesStaleNotice: processesStaleNotice, processesError: processesError,
                portsSnapshot: portsSnapshot, portsStaleNotice: portsStaleNotice, portsError: portsError,
                startupSnapshot: startupSnapshot, startupIsLoading: startupIsLoading, isProviderConfigured: isProviderConfigured)
        }
    }

    /// One reading: from its source while the panel is on screen, and else the one held. Each
    /// is read apart from the others, so a view updates only for what it shows.
    private func reading<Value>(_ reading: KeyPath<Readings, Value>, _ latest: @autoclosure () -> Value) -> Value {
        if let held { held[keyPath: reading] } else { latest() }
    }

    // MARK: Readings

    var sample: ResourceSample { reading(\.sample, sampler.sample) }

    var networkSnapshot: NetworkSnapshot? { reading(\.networkSnapshot, network.snapshot) }
    var networkStaleNotice: String? { reading(\.networkStaleNotice, network.staleNotice) }
    /// Why there is no list of connections.
    var networkError: String? { reading(\.networkError, network.error) }
    /// What is wrong with the history of them.
    var networkHistoryNotice: String? { reading(\.networkHistoryNotice, network.historyNotice) }
    var captureStatus: Sniffer.Status { reading(\.captureStatus, network.captureStatus) }
    var broker: CaptureBroker.Status { reading(\.broker, network.broker) }
    var accessBusy: Bool { reading(\.accessBusy, network.accessBusy) }
    var accessError: String? { reading(\.accessError, network.accessError) }

    var processesSnapshot: ProcessSnapshot? { reading(\.processesSnapshot, processes.snapshot) }
    var processesStaleNotice: String? { reading(\.processesStaleNotice, processes.staleNotice) }
    var processesError: String? { reading(\.processesError, processes.error) }

    var portsSnapshot: PortsSnapshot? { reading(\.portsSnapshot, ports.snapshot) }
    var portsStaleNotice: String? { reading(\.portsStaleNotice, ports.staleNotice) }
    var portsError: String? { reading(\.portsError, ports.error) }

    var startupSnapshot: StartupSnapshot? { reading(\.startupSnapshot, startup.snapshot) }
    var startupIsLoading: Bool { reading(\.startupIsLoading, startup.isLoading) }

    var isProviderConfigured: Bool {
        reading(\.isProviderConfigured, !settings.providerCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    // MARK: Actions

    func keepProcessesCurrent() async { await processes.keepCurrent() }
    func refreshProcesses() async { await processes.refresh() }
    func refreshPorts() async { await ports.refresh() }
    func refreshStartup() async { await startup.refresh() }

    func refreshBroker() { network.refreshBroker() }
    func installBroker() async -> Bool { await network.installBroker() }

    /// Whether the broker was removed, and why not. The panel can close during the
    /// administrator dialog, and `accessError` is then the one it closed on.
    func removeBroker() async -> (done: Bool, error: String?) {
        let done = await network.removeBroker()
        return (done, network.accessError)
    }

    func lookup(_ request: ExplainRequest) async throws -> Rule? { try await explainer.lookup(request) }
    func call(for request: ExplainRequest) -> Task<Rule, Error>? { explainer.call(for: request) }
    func startCall(_ request: ExplainRequest) -> Task<Rule, Error> { explainer.startCall(request) }
}
