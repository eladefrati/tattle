import Foundation
@testable import tattle

// The builders as most tests call them, with one table of signatures by path: each process
// reads as the file at its path, which is what a process runs unless a test says otherwise
// (`RunningCodeTests`). The app's own calls say how each process is read.

extension ProcessSnapshot {
    static func build(
        entries: [ProcessEntry], previous: ProcessSnapshot?, continuesPrevious: Bool = true,
        signature: (String) -> CodeSignature?, runningApp: (Int32) -> String? = { _ in nil },
        mainExecutable: (AppBundle) -> String? = { Bundle(path: $0.path)?.executablePath },
        responsible: (Int32) -> Int32? = ResponsibleProcess.pid(for:), takenAt: Date = Date()
    ) -> ProcessSnapshot {
        build(entries: entries.map { entry in entry.read { SignatureCache.ProcessReading(signature: signature($1)) } },
              previous: previous, continuesPrevious: continuesPrevious, bundleSignature: signature, runningApp: runningApp,
              mainExecutable: mainExecutable, responsible: responsible, takenAt: takenAt)
    }
}

extension ProcessEntry {
    /// The entry as the table lists it with `reading`, but for its name, which stays as it is.
    func read(_ reading: (Int32, String) -> SignatureCache.ProcessReading) -> ProcessEntry {
        guard let path else { return self }
        var entry = self
        let file = reading(pid, path)
        (entry.fileSignature, entry.differsFromFile) = (file.signature, file.differsFromFile)
        return entry
    }
}

extension PortsSnapshot {
    static func build(
        entries: [SocketEntry], services: ServiceNames,
        processes: (Int32) -> ProcessEntry?, signature: (String) -> CodeSignature?, takenAt: Date = Date()
    ) -> PortsSnapshot {
        build(entries: entries, services: services, processes: processes, executable: { signature($1) }, takenAt: takenAt)
    }
}

extension ConnectionOwner {
    static func resolve(
        pid: Int32, in byPid: [Int32: ProcessEntry], runningApp: (Int32) -> String?,
        responsible: (Int32) -> Int32? = ResponsibleProcess.pid(for:), signature: (String) -> CodeSignature?
    ) -> ConnectionOwner {
        resolve(pid: pid, in: byPid, runningApp: runningApp, responsible: responsible, executable: { signature($1) }, signature: signature)
    }
}

extension ProcessTable {
    static func read(
        fallback: ([Int32]) -> [Int32: ProcessUsage] = ProcessUsageFallback.read, signature: (String) -> CodeSignature?
    ) throws -> [ProcessEntry] {
        try read(fallback: fallback, reading: { SignatureCache.ProcessReading(signature: signature($1)) })
    }

    static func list(signature: (String) -> CodeSignature?) throws -> [ProcessEntry] {
        try list(reading: { SignatureCache.ProcessReading(signature: signature($1)) })
    }
}

extension NetworkObserver {
    convenience init(
        store: ConnectionStore, rules: RuleStore, settings: AppSettings,
        socketTable: @escaping @Sendable () throws -> [SocketEntry] = { try SocketTable.read() },
        processRecords: @escaping @Sendable () -> ProcessRecords? = { ProcessTable.records() },
        running: RunningProcesses = .kernel,
        signature: @escaping @Sendable (String) -> CodeSignature?,
        sniffer: @escaping SnifferFactory = { Sniffer(onEvents: $0, onStatus: $1) }
    ) {
        self.init(store: store, rules: rules, settings: settings, socketTable: socketTable, processRecords: processRecords,
                  running: running, signature: signature, executable: { _, path, _ in SignatureCache.ProcessReading(signature: signature(path)) }, sniffer: sniffer)
    }
}
