import Foundation
import Observation

/// Reads the socket table on demand and keeps names and signatures cached.
@MainActor @Observable
final class PortsObserver {
    private(set) var snapshot: PortsSnapshot?
    private(set) var error: String?
    private let signatures = SignatureCache()
    private var services: ServiceNames?
    /// The last sweep that began, running or done.
    private var sweeping: Task<Void, Never>?
    /// The sweep that begins when that one is done, and answers every refresh asked for until then.
    private var following: Task<Void, Never>?
    private let loadServices: @Sendable () -> ServiceNames
    private let socketTable: @Sendable () throws -> [SocketEntry]
    private let processes: @Sendable () throws -> [ProcessEntry]

    /// Said above the list while the last reading failed and the list is an older one.
    var staleNotice: String? { StaleNotice.text(for: "ports", from: snapshot?.takenAt, error: error) }

    init(loadServices: @escaping @Sendable () -> ServiceNames = { ServiceNames.load() },
         socketTable: @escaping @Sendable () throws -> [SocketEntry] = { try SocketTable.read() },
         // Listed without their signatures: each listener's is read when it is named.
         processes: @escaping @Sendable () throws -> [ProcessEntry] = { try ProcessTable.list(signature: { _, _ in nil }) }) {
        self.loadServices = loadServices
        self.socketTable = socketTable
        self.processes = processes
    }

    /// Sweeps never overlap, so an older one cannot land after a newer one. A refresh asked for
    /// during a sweep gets another after it: what it was asked for, a listener that was quit,
    /// may have changed since that sweep read it.
    func refresh() async {
        let next = following ?? Task { [sweeping] in
            await sweeping?.value
            self.sweeping = following
            following = nil
            await sweep()
        }
        following = next
        await next.value
    }

    private func sweep() async {
        let signatures = signatures
        let cached = services
        let (loadServices, socketTable, processes) = (loadServices, socketTable, processes)
        // /etc/services is read here, not on the main actor: parsing it is slow enough to hold
        // the panel at the first refresh.
        let (services, result) = await Task.detached(priority: .userInitiated) { () -> (ServiceNames, Result<PortsSnapshot, Error>) in
            let services = cached ?? loadServices()
            return (services, Result {
                let entries = try socketTable()
                let byPid = Dictionary(try processes().map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
                return PortsSnapshot.build(
                    entries: entries, services: services,
                    processes: { byPid[$0] }, executable: signatures.signature(of:at:))
            })
        }.value
        self.services = services
        switch result {
        case .success(let snapshot):
            self.snapshot = snapshot
            error = nil
        case .failure(let failure):
            error = String(describing: failure)
            Log.app.error("ports snapshot failed: \(failure, privacy: .public)")
        }
    }
}
