import AppKit
import Foundation
import Observation

/// Polls the socket table for the whole run, keeps history, and publishes the open
/// connections with their owners and, when the sniffer has packet access, their names.
@MainActor @Observable
final class NetworkObserver {
    private(set) var snapshot: NetworkSnapshot?
    /// Why the last reading failed; nil once one succeeds.
    private(set) var error: String?
    /// Why history could not be read, or the last reading could not be written to it. The list
    /// is current all the same.
    private(set) var historyError: String?
    /// Said above the list while the last reading failed and the list is an older one.
    var staleNotice: String? { StaleNotice.text(for: "connections", from: snapshot?.takenAt, error: error) }
    private(set) var captureStatus: Sniffer.Status = .stopped
    /// Installing or removing the broker is under way: the administrator dialog is up.
    private(set) var accessBusy = false
    /// Why the last install or removal failed, until the next attempt.
    private(set) var accessError: String?
    /// What is installed against what this build would install; read again when Packet access
    /// opens and after every install or removal.
    private(set) var broker = CaptureBroker.status()

    private let store: ConnectionStore
    private let rules: RuleStore
    private let settings: AppSettings
    private let socketTable: @Sendable () throws -> [SocketEntry]
    private let signature: @Sendable (String) -> CodeSignature?
    private let executable: @Sendable (Int32, String, RunningCode.State?) -> SignatureCache.ProcessReading
    private var tracker = ConnectionTracker()
    private var owners: [Int32: ConnectionOwner] = [:]
    /// The owners that rest on a reading that was not settled, each with how many more times
    /// it is read again when its process opens a connection.
    private var ownersToReadAgain: [Int32: Int] = [:]
    private var known = ReachedAddresses()
    private var names = PendingNames()
    /// What a name is, by the knowledge base, looked up once per name and dropped when a
    /// rule is written, or when there are `kindCapacity` of them.
    private var kinds: [String: ConnectionName.Kind] = [:]
    private var kindsRevision = 0
    /// Flow events the mailbox dropped, in all and since the log last said so.
    private(set) var eventsDropped = 0
    private var unreportedDrops = 0
    private var lastDropReport = Date.distantPast
    private var dropReportPending = false
    private var lastTouch = Date.distantPast
    private var lastPrune = Date.distantPast
    private var task: Task<Void, Never>?
    /// The reading of history that `start` began.
    private var history: Task<Void, Never>?
    private var sniffer: Sniffer?
    private var isPolling = false
    /// A reading was asked for that no table has been taken for yet.
    private var pollRequested = false
    /// The task in which the reading being made reads its table.
    private var tableBeingTaken: Task<Taken, Error>?
    /// The readings taken while another resolved its owners, or asked for meanwhile, oldest first.
    private var heldReadings: [HeldReading] = []
    /// Takes those readings, one at a time.
    private var taking: Task<Void, Never>?
    private var promptPollScheduled = false
    /// A flow opened since the last reading made for one was asked for.
    private var openedSincePromptPoll = false
    private let processRecords: @Sendable () -> ProcessRecords?
    private let running: RunningProcesses
    private let makeSniffer: SnifferFactory

    /// Builds the sniffer from where its events and its status go; a test gives one a capture
    /// of its own.
    typealias SnifferFactory = (_ onEvents: @escaping @Sendable ([FlowEvent]) -> Void, _ onStatus: @escaping @Sendable (Sniffer.Status) -> Void) -> Sniffer

    /// The most names whose kind is remembered. Whoever sends a handshake picks its name, so
    /// names arrive without limit; past this many the memo starts again.
    static let kindCapacity = 4096

    /// The most flow events handled in one turn of the main actor, so that whatever else
    /// waits for it, the panel included, waits for no more than these.
    static let eventBatch = 64

    /// How long after a reading made for a flow that opened the next such reading is made,
    /// for the flows that opened meanwhile.
    static let promptPollDelay: Duration = .milliseconds(20)

    /// How many times an owner is read again for a reading that was not settled. A file that
    /// keeps changing never settles, and each reading of it reads the file's signature.
    static let ownerReadings = 3

    /// The most readings held for their turn while another resolves its owners. Each holds a
    /// whole socket table, and a burst of flows asks for one every `promptPollDelay`. A
    /// reading asked for past these is taken once those held have been folded.
    static let readingsHeld = 64

    /// One reading as it was taken: the socket table and, read in the same moment, the lines
    /// of the processes whose owner it may take to resolve, each with the kernel's number for
    /// its program, its hash of the code and what it held of the code.
    private struct Taken: Sendable {
        var at: Date
        var entries: [SocketEntry]
        /// The pids whose lines were read.
        var pids: Set<Int32> = []
        /// Those that had an owner their process no longer matched (`ConnectionOwner.unresolved`).
        var replaced: Set<Int32> = []
        var programVersions: [Int32: Int32] = [:]
        var codeHashes: [Int32: Data] = [:]
        var codes: [Int32: RunningCode.State] = [:]
        /// Nil when there was no line to read, or the process table could not be read.
        var lines: ProcessLines?
    }

    private enum HeldReading: Sendable {
        case taken(Taken)
        /// Why the socket table could not be read.
        case failed(String)
    }

    /// `signature` reads a file's signature and `executable` a process's, for its pid, its
    /// executable's path and what the kernel held of its code before its line was read.
    /// `running` says what a pid runs now.
    init(store: ConnectionStore, rules: RuleStore, settings: AppSettings,
         socketTable: @escaping @Sendable () throws -> [SocketEntry] = { try SocketTable.read() },
         processRecords: @escaping @Sendable () -> ProcessRecords? = { ProcessTable.records() },
         running: RunningProcesses = .kernel,
         signature: (@Sendable (String) -> CodeSignature?)? = nil,
         executable: (@Sendable (Int32, String, RunningCode.State?) -> SignatureCache.ProcessReading)? = nil,
         sniffer: @escaping SnifferFactory = { Sniffer(onEvents: $0, onStatus: $1) }) {
        makeSniffer = sniffer
        self.store = store
        self.rules = rules
        self.settings = settings
        self.socketTable = socketTable
        self.processRecords = processRecords
        self.running = running
        let signatures = SignatureCache()
        self.signature = signature ?? { signatures.signature(at: $0) }
        self.executable = executable ?? { signatures.reading(of: $0, at: $1, lastSeen: $2) }
    }

    /// Returns at once: history is read off the main actor, since a long one takes long
    /// enough to hold up the launch. Every reading waits for it (`poll`).
    func start(every interval: Duration = .seconds(2)) {
        guard task == nil else { return }
        history = Task { [weak self] in await self?.readHistory() }
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(for: interval)
            }
        }
        let mailbox = FlowEventMailbox()
        let sniffer = makeSniffer(
            { [weak self] events in
                if mailbox.add(events) { Task { @MainActor in await self?.drain(mailbox) } }
            },
            { [weak self] status in Task { @MainActor in self?.captureStatus = status } })
        sniffer.start()
        self.sniffer = sniffer
    }

    /// Ends the rows the previous run left open and takes in the addresses reached before.
    private func readHistory() async {
        let store = store
        do {
            let (stale, reached) = try await Task.detached(priority: .utility) { (try store.closeStale(), try store.knownAddresses()) }.value
            if stale > 0 { Log.app.info("closed \(stale) connections left open by the previous run") }
            known.formUnion(reached)
        } catch {
            historyError = String(describing: error)
            Log.app.error("connection history unavailable: \(error, privacy: .public)")
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        sniffer?.stop()
        sniffer = nil
    }

    /// Opens the capture again now, after the broker was installed or removed, instead
    /// of at the next retry.
    func restartCapture() {
        sniffer?.stop()
        sniffer?.start()
    }

    /// Installs the broker through the administrator dialog. Held here rather than in
    /// a view so that the install and its outcome do not depend on the panel being open.
    func installBroker() async -> Bool {
        await access { try CaptureBroker.install() }
    }

    func removeBroker() async -> Bool {
        await access { try CaptureBroker.remove() }
    }

    func refreshBroker() {
        broker = CaptureBroker.status()
    }

    private func access(_ action: @escaping @Sendable () throws -> Void) async -> Bool {
        guard !accessBusy else { return false }
        accessBusy = true
        accessError = nil
        defer {
            accessBusy = false
            refreshBroker()
        }
        do {
            try await Task.detached { try action() }.value
            restartCapture()
            return true
        } catch let error as CaptureBroker.InstallError {
            accessError = error.text
        } catch {
            accessError = error.localizedDescription
        }
        return false
    }

    /// How much is held of what the sniffer reported: outcomes and openings waiting for their
    /// connections, and names whose kind is remembered.
    var held: (outcomes: Int, openings: Int, kinds: Int) { (names.count, names.openingCount, kinds.count) }

    // MARK: Sniffer events

    /// Handles what the mailbox holds, a batch a turn, until it is empty.
    private func drain(_ mailbox: FlowEventMailbox) async {
        while let next = mailbox.take(Self.eventBatch) {
            eventsDropped += next.dropped
            unreportedDrops += next.dropped
            reportDrops()
            handle(next.events)
            await Task.yield()
        }
    }

    /// Says in the log how many events were dropped, once a second at most: a flood drops
    /// them at every batch. What is counted within a second of the last line is said when
    /// the second is up, whether or not more events come.
    private func reportDrops() {
        guard unreportedDrops > 0, !dropReportPending else { return }
        let wait = 1 - Date().timeIntervalSince(lastDropReport)
        guard wait > 0 else {
            Log.sniffer.notice("dropped \(self.unreportedDrops) flow events that arrived faster than they were handled; their connections go without a name")
            unreportedDrops = 0
            lastDropReport = Date()
            return
        }
        dropReportPending = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            self?.dropReportPending = false
            self?.reportDrops()
        }
    }

    private func handle(_ events: [FlowEvent]) {
        let now = Date()
        let outcomes = names.apply(events, at: now, kind: { kind(of: $0, source: $1) })
        for (flow, outcome, openedAt) in outcomes {
            if let reason = outcome.reason {
                Log.sniffer.debug("no name for \(flow.text, privacy: .public): \(String(describing: reason), privacy: .public)")
            }
            attach(outcome, to: flow, openedAt: openedAt)
        }
        // On their history records too, which may already be closed: one write for them all.
        do {
            try store.record(outcomes)
        } catch {
            Log.app.error("connection name write failed: \(error, privacy: .public)")
        }
        for event in events where event.kind == .opened { confirmOutbound(event.key, openedAt: Date(timeIntervalSince1970: event.start)) }
        for event in events where event.kind == .accepted { confirmInbound(event.key, acceptedAt: Date(timeIntervalSince1970: event.start)) }
        if events.contains(where: { $0.kind == .opened }) { schedulePromptPoll() }
    }

    /// A seen opening settles the direction of a connection the socket table already showed.
    /// One a reading has yet to publish is left to that reading, which asks whether its opening
    /// was seen.
    func confirmOutbound(_ flow: FlowKey, openedAt: Date) {
        for connection in tracker.confirmOutbound(flow: flow, openedAt: openedAt) {
            guard snapshot?.connections.contains(where: { $0.id == connection.id }) == true else { continue }
            let isNew = known.isFirstContact(connection)
            if var snapshot, snapshot.confirmOutbound(id: connection.id, isNew: isNew) { self.snapshot = snapshot }
            do {
                try store.setDirection(.outbound, key: connection.id)
            } catch {
                Log.app.error("connection direction write failed: \(error, privacy: .public)")
            }
        }
    }

    /// A seen SYN-ACK of this Mac's settles as inbound a connection the socket table already
    /// showed, which its local port alone may have read as this Mac reaching out. A row that
    /// was a first contact for that gives the mark up, and its address is no longer one this
    /// Mac reached, unless another connection reached it (`ReachedAddresses`). One a reading
    /// has yet to publish is left to that reading.
    func confirmInbound(_ flow: FlowKey, acceptedAt: Date) {
        for connection in tracker.confirmInbound(flow: flow, acceptedAt: acceptedAt) {
            guard var snapshot, snapshot.confirmInbound(id: connection.id) else { continue }
            self.snapshot = snapshot
            known.cameIn(connection)
            do {
                try store.setDirection(.inbound, key: connection.id)
            } catch {
                Log.app.error("connection direction write failed: \(error, privacy: .public)")
            }
        }
    }

    /// A name from a DNS reply is only a guess about the address and is attacker-influenced,
    /// so it is never a relay or cover name, whatever the knowledge base says of it.
    func kind(of name: String, source: NameSource) -> ConnectionName.Kind {
        if source == .dns { return .destination }
        if rules.revision != kindsRevision {
            kinds = [:]
            kindsRevision = rules.revision
        }
        if let kind = kinds[name] { return kind }
        // Only the shipped rules say what a name is, so the file is not read: a model's
        // answer is free text, and a row another process wrote there could fail the lookup.
        let candidates: [Rule]
        do {
            candidates = try rules.shippedCandidates(kind: .host, key: name)
        } catch {
            // Not remembered: a lookup that failed says nothing about the name.
            Log.app.error("rule lookup for a connection's name failed: \(error, privacy: .public)")
            return .destination
        }
        let category = candidates.first?.category
        let kind = ConnectionName.kind(forCategory: category)
        if kinds.count >= Self.kindCapacity { kinds = [:] }
        kinds[name] = kind
        return kind
    }

    /// Puts the outcome on the live row, if the socket table has shown the connection yet.
    private func attach(_ outcome: NameOutcome, to flow: FlowKey, openedAt: Date) {
        if var snapshot, snapshot.attach(outcome, to: flow, openedAt: openedAt) {
            self.snapshot = snapshot
        } else {
            Log.sniffer.debug("outcome for \(flow.text, privacy: .public) arrived with no live connection")
        }
    }

    /// A connection just opened on the wire: read the socket table at once, before the
    /// connection can close or its process exit. The flows of a burst that open within the
    /// delay after a reading was asked for share the next one, asked for when the delay is up,
    /// so a flow waits no longer than the delay and a burst is read once a delay.
    private func schedulePromptPoll() {
        guard !promptPollScheduled else {
            openedSincePromptPoll = true
            return
        }
        promptPollScheduled = true
        Task { [weak self] in
            repeat {
                guard let self else { return }
                openedSincePromptPoll = false
                // Not waited for: the delay runs from when the reading was asked for.
                Task { await self.poll() }
                try? await Task.sleep(for: Self.promptPollDelay)
            } while self?.openedSincePromptPoll == true
            self?.promptPollScheduled = false
        }
    }

    // MARK: Polling

    /// One reading of the socket table. Readings are folded one at a time, in the order their
    /// tables were read, so an older table is never folded in after a newer one and closes
    /// connections that are still there. One asked for while another resolves its owners takes
    /// its table at once and is folded when its turn comes (`askedMeanwhile`), and is not waited
    /// for here: resolving owners can take seconds, at launch above all, and a connection that
    /// opens and closes meanwhile would otherwise be in no table. Tests take their readings
    /// here, under the same rule. A reading waits for the history `start` reads, so that none
    /// adds rows before the previous run's are closed, or marks a first contact without the
    /// addresses reached before.
    func poll() async {
        await history?.value
        guard !isPolling, taking == nil else {
            askedMeanwhile()
            return
        }
        isPolling = true
        await read()
        await foldHeld()
        isPolling = false
    }

    /// Reads the socket table and the owners of the connections that open in it, and folds
    /// them in. The owners are resolved in the task that follows the table's (`take`) without
    /// coming back here in between, so the reading comes back whole.
    private func read() async {
        let now = Date()
        let (signature, executable, readAgain, readings) = (signature, executable, ownersToReadAgain, Self.ownerReadings)
        // Nothing else is being folded, so the tracker and the owners are as the fold will find them.
        let table = takingTable(at: now, wide: false)
        tableBeingTaken = table
        defer { tableBeingTaken = nil }
        let reading: (taken: Taken, owners: [Int32: ConnectionOwner], readAgain: [Int32: Int])
        do {
            reading = try await Task.detached(priority: .utility) {
                let taken = try await table.value
                let resolved = Self.resolve(taken.pids, taken: taken, readAgain: readAgain, readings: readings, signature: signature, executable: executable)
                return (taken, resolved.owners, resolved.readAgain)
            }.value
        } catch {
            self.error = String(describing: error)
            return
        }
        error = nil
        fold(entries: reading.taken.entries, resolved: reading.owners, readAgain: reading.readAgain, now: now)
    }

    /// Starts taking the table, against the tracker and the owners as they are now.
    private func takingTable(at now: Date, wide: Bool) -> Task<Taken, Error> {
        let (socketTable, processRecords, running, tracker) = (socketTable, processRecords, running, tracker)
        // An owner the process table could not be read for is read at every reading until it
        // can be, whether or not its process opens another connection.
        let unknown = Set(self.owners.filter { $0.value == .unknown }.keys)
        let owners = owners.filter { ownersToReadAgain[$0.key] == nil && !unknown.contains($0.key) }
        return Task.detached(priority: .utility) {
            try Self.take(at: now, wide: wide, socketTable: socketTable, processRecords: processRecords, running: running,
                          tracker: tracker, owners: owners, unknown: unknown)
        }
    }

    /// Reads the socket table and, in the same moment, the lines of the owners to resolve: a
    /// process can exit within milliseconds of opening a connection, so its line is read before
    /// the main actor or any signature read can hold it up. The kernel's number for each
    /// one's program and its hash of the code are read before its line: a process that
    /// replaces itself in between then keeps a number that is not its owner's, and is read
    /// again at its next connection. `wide` reads the line of every process that opens a
    /// connection, known or not, for a table folded later: which owners are known has changed
    /// by then.
    private nonisolated static func take(
        at now: Date, wide: Bool, socketTable: () throws -> [SocketEntry], processRecords: () -> ProcessRecords?, running: RunningProcesses,
        tracker: ConnectionTracker, owners: [Int32: ConnectionOwner], unknown: Set<Int32>
    ) throws -> Taken {
        var taken = Taken(at: now, entries: try socketTable())
        let opened = tracker.openingPids(taken.entries).union(unknown)
        guard !opened.isEmpty else { return taken }
        let records = processRecords()
        let unresolved = ConnectionOwner.unresolved(opened: opened, known: owners, running: running)
        taken.replaced = unresolved.filter { owners[$0] != nil }
        taken.pids = wide ? opened : unresolved
        for pid in taken.pids {
            taken.programVersions[pid] = running.programVersion(pid)
            taken.codeHashes[pid] = running.codeHash(pid)
            taken.codes[pid] = running.code(pid)
        }
        taken.lines = records?.lines(taken.pids)
        return taken
    }

    /// A reading asked for while another is being made or folded. While that one resolves
    /// its owners, which is what can take long, the table is taken now and held for its turn.
    /// Otherwise it is taken once the readings held have been folded, and so is one asked for
    /// while a table is being taken or as many are held as may be: folding is the main
    /// actor's own work, and more tables to fold only add to it.
    private func askedMeanwhile() {
        guard tableBeingTaken != nil, taking == nil, heldReadings.count < Self.readingsHeld else {
            pollRequested = true
            return
        }
        taking = Task { [weak self] in await self?.takeHeld() }
    }

    /// Takes a table and holds it, and another for a reading asked for meanwhile, while a
    /// reading is still resolving its owners.
    private func takeHeld() async {
        repeat {
            // After the table of the reading being made, so that tables are held in the order
            // they were read.
            _ = await tableBeingTaken?.result
            pollRequested = false
            do {
                heldReadings.append(.taken(try await takingTable(at: Date(), wide: true).value))
            } catch {
                heldReadings.append(.failed(String(describing: error)))
            }
        } while pollRequested && tableBeingTaken != nil && heldReadings.count < Self.readingsHeld
        taking = nil
        await drain()
    }

    /// Folds the readings held, unless one is being made or folded: that one folds them after
    /// its own.
    private func drain() async {
        guard !isPolling else { return }
        isPolling = true
        await foldHeld()
        isPolling = false
    }

    /// Folds the readings held, oldest first, until none is held, being taken or asked for.
    /// Each is folded in a turn of the main actor of its own, so that whatever else waits for
    /// it, the panel included, waits for no more than one fold.
    private func foldHeld() async {
        while true {
            if !heldReadings.isEmpty {
                await Task.yield()
                await fold(heldReadings.removeFirst())
            } else if let taking {
                await taking.value
            } else if pollRequested {
                taking = Task { [weak self] in await self?.takeHeld() }
            } else {
                return
            }
        }
    }

    /// Folds a reading that was held: the owners its connections need now are resolved from
    /// the lines read with its table, since the readings folded before it have resolved some
    /// of them. One of those is not the owner of a pid whose process had replaced itself with
    /// another program by the time this table was taken: it is told by what was read with
    /// the table, as any owner is by what the kernel says (`ConnectionOwner.unresolved`).
    private func fold(_ held: HeldReading) async {
        guard case .taken(let taken) = held else {
            if case .failed(let why) = held { error = why }
            return
        }
        let unknown = Set(owners.filter { $0.value == .unknown }.keys)
        let opened = tracker.openingPids(taken.entries).union(unknown)
        // A process with no line or no path then is not told from its owner by its name.
        let then = RunningProcesses(
            executable: { taken.lines?.entries[$0]?.path }, commandName: { _ in nil }, started: { taken.lines?.entries[$0]?.started },
            programVersion: { taken.programVersions[$0] }, codeHash: { taken.codeHashes[$0] })
        let replaced = ConnectionOwner.unresolved(opened: opened.filter { owners[$0] != nil }, known: owners, running: then)
        let unresolved = opened.filter { pid in
            taken.pids.contains(pid)
                && (taken.replaced.contains(pid) || replaced.contains(pid) || owners[pid] == nil || unknown.contains(pid) || ownersToReadAgain[pid] != nil)
        }
        var resolved: (owners: [Int32: ConnectionOwner], readAgain: [Int32: Int]) = ([:], ownersToReadAgain)
        if !unresolved.isEmpty {
            let (signature, executable, readAgain, readings) = (signature, executable, ownersToReadAgain, Self.ownerReadings)
            resolved = await Task.detached(priority: .utility) {
                Self.resolve(unresolved, taken: taken, readAgain: readAgain, readings: readings, signature: signature, executable: executable)
            }.value
        }
        // An owner whose line was not read with this table is read with the next.
        for pid in opened where owners[pid] == nil && resolved.owners[pid] == nil { resolved.owners[pid] = .unknown }
        error = nil
        fold(entries: taken.entries, resolved: resolved.owners, readAgain: resolved.readAgain, now: taken.at)
    }

    /// The owners of `unresolved`, from the lines read with the table (`taken`), and how many
    /// more times each is to be read. An owner is resolved once per process and program
    /// (`ConnectionOwner.unresolved`). One that rests on a reading that was not settled is the
    /// owner of the connections opening now, and is read again for the next, a few times at
    /// most. One the process table could not be read for is among `unresolved` until it is read.
    private nonisolated static func resolve(
        _ unresolved: Set<Int32>, taken: Taken, readAgain: [Int32: Int], readings: Int,
        signature: (String) -> CodeSignature?, executable: (Int32, String, RunningCode.State?) -> SignatureCache.ProcessReading
    ) -> (owners: [Int32: ConnectionOwner], readAgain: [Int32: Int]) {
        let (lines, programVersions, codeHashes, codes) = (taken.lines, taken.programVersions, taken.codeHashes, taken.codes)
        var result: [Int32: ConnectionOwner] = [:]
        var readAgain = readAgain
        for pid in unresolved {
            let readingsLeft = readAgain[pid]
            readAgain[pid] = readingsLeft.flatMap { $0 > 1 ? $0 - 1 : nil }
            // What is known of an owner is better than nothing: one read again keeps it
            // when its process, or the table, is no longer there to read.
            if readingsLeft != nil, lines?.entries[pid]?.path == nil { continue }
            // With no lines, none of these is known to have exited.
            guard let lines else {
                result[pid] = .unknown
                continue
            }
            var isSettled = true
            result[pid] = ConnectionOwner.resolve(
                pid: pid, in: lines.entries,
                runningApp: { NSRunningApplication(processIdentifier: $0)?.bundleURL?.path },
                responsible: { lines.responsible[$0] }, programVersion: programVersions[pid], codeHash: codeHashes[pid],
                executable: { process, path in
                    let reading = executable(process, path, codes[process])
                    if !reading.isSettled { isSettled = false }
                    return reading.signature
                }, signature: signature)
            if isSettled {
                readAgain[pid] = nil
            } else if readingsLeft == nil {
                readAgain[pid] = readings
            }
        }
        return (result, readAgain)
    }

    /// Takes one reading of the table, with the owners resolved for it, into the tracker, the
    /// history and the snapshot. An opening seen while the reading was made settles its
    /// connection here, as one seen before it does (`PendingNames.openingSeen`), and so does
    /// this Mac's answer to a peer's. A pid whose connections all closed is forgotten.
    private func fold(entries: [SocketEntry], resolved: [Int32: ConnectionOwner], readAgain: [Int32: Int], now: Date) {
        let changes = tracker.update(entries: entries, at: now, outboundSeen: { names.openingSeen($0, at: now) },
                                     inboundSeen: { names.acceptedSeen($0, at: now) })
        owners.merge(resolved) { _, new in new }
        ownersToReadAgain = readAgain

        var opened: [LiveConnection] = []
        for connection in changes.opened {
            let owner = owners[connection.pid] ?? .unknown
            let isNew = known.isFirstContact(connection)
            opened.append(LiveConnection(connection: connection, owner: owner, isNew: isNew, outcome: names.outcome(for: connection)))
        }

        for connection in changes.closed { known.closed(connection) }

        let openPids = Set(tracker.live.values.map(\.pid))
        owners = owners.filter { openPids.contains($0.key) }
        ownersToReadAgain = ownersToReadAgain.filter { openPids.contains($0.key) }
        names.prune(now: now, keeping: Set(tracker.live.values.map(\.flowKey)))

        // Keep each live row's owner, "new" mark and name from when it opened; a row with no
        // outcome yet takes the one waiting for its connection, and one whose owner could not
        // be read takes the owner read since.
        let previous = Dictionary((snapshot?.connections ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var named: [LiveConnection] = []
        let live = tracker.open.map { connection in
            let before = previous[connection.id] ?? opened.first { $0.id == connection.id }
            var row = LiveConnection(connection: connection,
                                     owner: before?.owner ?? owners[connection.pid] ?? .unknown,
                                     isNew: before?.isNew ?? false,
                                     outcome: before?.outcome ?? names.outcome(for: connection))
            if row.owner == .unknown, let owner = owners[connection.pid], owner != .unknown {
                row.owner = owner
                named.append(row)
            }
            return row
        }
        record(opened: opened, named: named, closed: changes.closed, now: now)
        snapshot = NetworkSnapshot(connections: live, takenAt: now)
    }

    /// Writes one reading to history: the connections that opened, the owners read after
    /// their connections opened, and the connections that closed. Each write stands alone,
    /// so one that fails leaves the rest to be made; the last failure is `historyError`, and
    /// the log says how many there were. A refresh or a pruning that fails is tried again at
    /// the next reading.
    private func record(opened: [LiveConnection], named: [LiveConnection], closed: [Connection], now: Date) {
        var failures = 0
        var last: Error?
        func write(_ change: () throws -> Void) {
            do {
                try change()
            } catch {
                failures += 1
                last = error
            }
        }
        for live in opened { write { try store.open(ConnectionRecord(live)) } }
        for live in named { write { try store.setOwner(ConnectionRecord(live)) } }
        for connection in closed {
            write { try store.close(key: connection.id, lastSeen: connection.lastSeen, ended: connection.ended ?? now) }
        }
        if now.timeIntervalSince(lastTouch) > 60 {
            write {
                try store.touch(keys: Array(tracker.live.keys), at: now)
                lastTouch = now
            }
        }
        if now.timeIntervalSince(lastPrune) > 3600 {
            write {
                let cutoff = now.addingTimeInterval(-Double(settings.retentionDays) * 86400)
                let pruned = try store.prune(endedBefore: cutoff)
                if pruned > 0 { Log.app.info("pruned \(pruned) connections older than \(self.settings.retentionDays) days") }
                lastPrune = now
            }
        }
        historyError = last.map { String(describing: $0) }
        if let last { Log.app.error("\(failures) connection history writes failed, the last with: \(last, privacy: .public)") }
    }
}
