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
    /// Why the addresses reached before could not be read from history, in plain words. They are
    /// read at launch alone, so this stays for the run.
    private var historyUnread: String?
    /// Why history is not being saved, in plain words: the last write failed, or left out a
    /// connection's row, or the launch's failed and none has been made since.
    private var historyUnsaved: String?
    /// Said above the list, which is current all the same, while history is not being saved or
    /// what it held is not known.
    var historyNotice: String? {
        if let historyUnsaved { return "Connection history is not being saved: \(historyUnsaved)" }
        return historyUnread.map { "Connection history could not be read when Tattle started, so addresses reached before then show as first contacts: \($0)" }
    }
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
    /// What readings and flow events are to change in history, in the order they came, until it
    /// is written (`writeHistory`). Both go through here: a name, an owner, a direction or a close
    /// finds its row by a search, so one written ahead of a row still held would find none.
    private var heldChanges: [ConnectionStore.Change] = []
    /// Writes them once they have been held for `historyHold`.
    private var heldWrite: Task<Void, Never>?
    /// The last write failed, and what it was to make is still held.
    private var isWriteFailing = false
    private var lastTry: ContinuousClock.Instant?
    /// How many changes were dropped from those held since the log last said so.
    private var unreportedLosses = 0
    /// `stop` has made the last write, and the database may be closed.
    private var hasStopped = false
    private var lastTouch = Date.distantPast
    private var lastPrune = Date.distantPast
    private var task: Task<Void, Never>?
    /// The reading of history that `start` began.
    private var history: Task<Void, Never>?
    private var sniffer: Sniffer?
    private var isPolling = false
    private var pollRequested = false
    private var promptPollScheduled = false
    /// A flow opened since the last reading made for one was asked for.
    private var openedSincePromptPoll = false
    private let processRecords: @Sendable () -> ProcessRecords?
    private let running: RunningProcesses
    private let makeSniffer: SnifferFactory
    private let historyHold: Duration
    private let clock: @Sendable () -> Date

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

    /// How many changes are held before they are written ahead of their time. The write is made on
    /// the main actor, so this bounds how long a flood of connections makes one take, and how much
    /// it leaves held; the changes of one reading are not split. The design has the measurement.
    static let heldCapacity = 256

    /// How many changes are kept while they cannot be written; past it a write is tried again at
    /// once, though not twice within `retryPause`, and the oldest are dropped when it fails. The write
    /// that succeeds at last makes them all at once on the main actor, so this bounds how long
    /// that takes, and how much is held through days of a full disk. The design has the measurement.
    static let keptCapacity = 4096

    static let retryPause: Duration = .seconds(1)

    /// How many seconds a write waits for another process that holds the database, the main actor
    /// with it. The write is tried again, so it is not worth a longer wait; the last one is not, and
    /// waits `AppDatabase.busyTimeout`.
    static let heldWait: TimeInterval = 0.25

    /// How long an open connection goes without its last-seen time refreshed in history.
    static let refreshInterval: TimeInterval = 300

    /// `signature` reads a file's signature and `executable` a process's, for its pid, its
    /// executable's path and what the kernel held of its code before its line was read.
    /// `running` says what a pid runs now. `historyHold` is how long a change to history is held
    /// at most before it is written, with those that came since: a transaction writes the whole of
    /// each page it changed, so the fewer there are, the less is written. `clock` gives the time a
    /// reading or a batch of flow events is dated by.
    init(store: ConnectionStore, rules: RuleStore, settings: AppSettings,
         socketTable: @escaping @Sendable () throws -> [SocketEntry] = { try SocketTable.read() },
         processRecords: @escaping @Sendable () -> ProcessRecords? = { ProcessTable.records() },
         running: RunningProcesses = .kernel,
         signature: (@Sendable (String) -> CodeSignature?)? = nil,
         executable: (@Sendable (Int32, String, RunningCode.State?) -> SignatureCache.ProcessReading)? = nil,
         historyHold: Duration = .seconds(30), clock: @escaping @Sendable () -> Date = { Date() },
         sniffer: @escaping SnifferFactory = { Sniffer(onEvents: $0, onStatus: $1) }) {
        makeSniffer = sniffer
        self.historyHold = historyHold
        self.clock = clock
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
        hasStopped = false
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

    /// Ends the rows the previous run left open and takes in the addresses reached before. The
    /// first is a write, and the second is made whether or not it fails.
    private func readHistory() async {
        let store = store
        let (stale, reached) = await Task.detached(priority: .utility) {
            (Result { try store.closeStale() }, Result { try store.knownAddresses() })
        }.value
        switch stale {
        case .success(let count):
            if count > 0 { Log.app.info("closed \(count) connections left open by the previous run") }
        case .failure(let error):
            historyUnsaved = AppDatabase.reason(for: error)
            Log.app.error("closing the connections left open by the previous run failed: \(error, privacy: .public)")
        }
        switch reached {
        case .success(let addresses):
            known.formUnion(addresses)
        case .failure(let error):
            historyUnread = AppDatabase.reason(for: error)
            Log.app.error("connection history unavailable: \(error, privacy: .public)")
        }
    }

    /// Ends the readings and writes what is held for history, with when the open connections were
    /// last seen: the next launch ends their rows there. Nothing is held or written after it, by a
    /// reading still under way either.
    func stop() {
        task?.cancel()
        task = nil
        sniffer?.stop()
        sniffer = nil
        guard !hasStopped else { return }
        if let snapshot { refreshLastSeen(at: snapshot.takenAt) }
        writeHistory(waiting: AppDatabase.busyTimeout)
        hasStopped = true
        heldWrite?.cancel()
        heldWrite = nil
        guard !heldChanges.isEmpty else { return }
        Log.app.error("\(self.heldChanges.count) connection history changes are lost: they could not be written before the end")
        heldChanges = []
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
        let now = clock()
        let outcomes = names.apply(events, at: now, kind: { kind(of: $0, source: $1) })
        for (flow, outcome, openedAt) in outcomes {
            if let reason = outcome.reason {
                Log.sniffer.debug("no name for \(flow.text, privacy: .public): \(String(describing: reason), privacy: .public)")
            }
            attach(outcome, to: flow, openedAt: openedAt)
        }
        // On their history records too, which may already be closed.
        var changes = outcomes.map { ConnectionStore.Change.name($0.outcome, flow: $0.flow, openedAt: $0.openedAt) }
        for event in events where event.kind == .opened { changes += confirmOutbound(event.key, openedAt: Date(timeIntervalSince1970: event.start)) }
        for event in events where event.kind == .accepted { changes += confirmInbound(event.key, acceptedAt: Date(timeIntervalSince1970: event.start)) }
        hold(changes)
        if events.contains(where: { $0.kind == .opened }) { schedulePromptPoll() }
    }

    /// A seen opening settles the direction of a connection the socket table already showed.
    /// One a reading has yet to publish is left to that reading, which asks whether its opening
    /// was seen. Returns what is to change in history.
    private func confirmOutbound(_ flow: FlowKey, openedAt: Date) -> [ConnectionStore.Change] {
        var changes: [ConnectionStore.Change] = []
        for connection in tracker.confirmOutbound(flow: flow, openedAt: openedAt) {
            guard snapshot?.connections.contains(where: { $0.id == connection.id }) == true else { continue }
            let isNew = known.isFirstContact(connection)
            if var snapshot, snapshot.confirmOutbound(id: connection.id, isNew: isNew) { self.snapshot = snapshot }
            changes.append(.setDirection(.outbound, key: connection.id))
        }
        return changes
    }

    /// A seen SYN-ACK of this Mac's settles as inbound a connection the socket table already
    /// showed, which its local port alone may have read as this Mac reaching out. A row that
    /// was a first contact for that gives the mark up, and its address is no longer one this
    /// Mac reached, unless another connection reached it (`ReachedAddresses`). One a reading
    /// has yet to publish is left to that reading. Returns what is to change in history.
    private func confirmInbound(_ flow: FlowKey, acceptedAt: Date) -> [ConnectionStore.Change] {
        var changes: [ConnectionStore.Change] = []
        for connection in tracker.confirmInbound(flow: flow, acceptedAt: acceptedAt) {
            guard var snapshot, snapshot.confirmInbound(id: connection.id) else { continue }
            self.snapshot = snapshot
            known.cameIn(connection)
            changes.append(.setDirection(.inbound, key: connection.id))
        }
        return changes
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

    /// One reading of the socket table. Readings never overlap: a reading that would
    /// have, runs after the current one, so an older table is never folded in after a
    /// newer one and closes connections that are still there. Tests take their readings here,
    /// under the same rule. A reading waits for the history `start` reads, so that none adds
    /// rows before the previous run's are closed, or marks a first contact without the
    /// addresses reached before.
    func poll() async {
        await history?.value
        guard !isPolling else {
            pollRequested = true
            return
        }
        isPolling = true
        repeat {
            pollRequested = false
            await read()
        } while pollRequested
        isPolling = false
    }

    /// Reads the socket table and, in the same moment, the lines of the owners to resolve: a
    /// process can exit within milliseconds of opening a connection, so its line is read before
    /// the main actor or any signature read can hold it up. The kernel's number for each
    /// one's program and its hash of the code are read before its line: a process that
    /// replaces itself in between then keeps a number that is not its owner's, and is read
    /// again at its next connection. The owners are resolved in the same task, so the reading
    /// comes back whole.
    private func read() async {
        let now = clock()
        // Readings never overlap, so the tracker and the owners are as the fold will find them.
        let (socketTable, processRecords, running, tracker) = (socketTable, processRecords, running, tracker)
        let (signature, executable, readAgain, readings) = (signature, executable, ownersToReadAgain, Self.ownerReadings)
        // An owner the process table could not be read for is read at every reading until it
        // can be, whether or not its process opens another connection.
        let unknown = Set(self.owners.filter { $0.value == .unknown }.keys)
        let owners = owners.filter { ownersToReadAgain[$0.key] == nil && !unknown.contains($0.key) }
        let reading: (entries: [SocketEntry], owners: [Int32: ConnectionOwner], readAgain: [Int32: Int])
        do {
            reading = try await Task.detached(priority: .utility) {
                let entries = try socketTable()
                let opened = tracker.openingPids(entries).union(unknown)
                guard !opened.isEmpty else { return (entries, [:], readAgain) }
                let records = processRecords()
                let unresolved = ConnectionOwner.unresolved(opened: opened, known: owners, running: running)
                var programVersions: [Int32: Int32] = [:]
                var codeHashes: [Int32: Data] = [:]
                var codes: [Int32: RunningCode.State] = [:]
                for pid in unresolved {
                    programVersions[pid] = running.programVersion(pid)
                    codeHashes[pid] = running.codeHash(pid)
                    codes[pid] = running.code(pid)
                }
                let lines = records?.lines(unresolved)
                let resolved = Self.resolve(unresolved, lines: lines, programVersions: programVersions, codeHashes: codeHashes, codes: codes,
                                            readAgain: readAgain, readings: readings, signature: signature, executable: executable)
                return (entries, resolved.owners, resolved.readAgain)
            }.value
        } catch {
            self.error = String(describing: error)
            return
        }
        error = nil
        fold(entries: reading.entries, resolved: reading.owners, readAgain: reading.readAgain, now: now)
    }

    /// The owners of `unresolved`, from the lines read with the table, and how many more times
    /// each is to be read. An owner is resolved once per process and program
    /// (`ConnectionOwner.unresolved`). One that rests on a reading that was not settled is the
    /// owner of the connections opening now, and is read again for the next, a few times at
    /// most. One the process table could not be read for is among `unresolved` until it is read.
    private nonisolated static func resolve(
        _ unresolved: Set<Int32>, lines: ProcessLines?, programVersions: [Int32: Int32], codeHashes: [Int32: Data],
        codes: [Int32: RunningCode.State], readAgain: [Int32: Int], readings: Int,
        signature: (String) -> CodeSignature?, executable: (Int32, String, RunningCode.State?) -> SignatureCache.ProcessReading
    ) -> (owners: [Int32: ConnectionOwner], readAgain: [Int32: Int]) {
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

    // MARK: History

    /// Takes one reading's changes to history: the connections that opened, the owners read after
    /// their connections opened, the connections that closed and, every few minutes, when the open
    /// ones were last seen. A refresh is written at once, so that a crash leaves no last-seen time
    /// older than `refreshInterval`, and before the pruning, which goes by it and waits until
    /// nothing is left from a write that failed. The pruning is a transaction of its own; its
    /// failure, which loses no row, is only logged, and the next is made in its turn.
    private func record(opened: [LiveConnection], named: [LiveConnection], closed: [Connection], now: Date) {
        guard !hasStopped else { return }
        hold(opened.map { .open(ConnectionRecord($0)) } + named.map { .setOwner(ConnectionRecord($0)) }
            + closed.map { .close(key: $0.id, lastSeen: $0.lastSeen, ended: $0.ended ?? now) })
        if now.timeIntervalSince(lastTouch) > Self.refreshInterval {
            refreshLastSeen(at: now)
            writeHistory()
        }
        if now.timeIntervalSince(lastPrune) > 3600, !isWriteFailing {
            lastPrune = now
            do {
                let cutoff = now.addingTimeInterval(-Double(settings.retentionDays) * 86400)
                let pruned = try store.prune(endedBefore: cutoff, waiting: Self.heldWait)
                if pruned > 0 { Log.app.info("pruned \(pruned) connections older than \(self.settings.retentionDays) days") }
            } catch {
                Log.app.error("pruning the connection history failed: \(error, privacy: .public)")
            }
        }
    }

    /// Holds when the open connections were last seen. It counts as refreshed from here on: a write
    /// that fails keeps it, so the next reading need not add it again. It takes the place of one held
    /// since before: a connection open then is in this one, or closed since, which says when it was
    /// last seen itself.
    private func refreshLastSeen(at date: Date) {
        heldChanges.removeAll { if case .touch = $0 { true } else { false } }
        heldChanges.append(.touch(keys: Array(tracker.live.keys), at: date))
        lastTouch = date
    }

    /// Keeps the changes for the next write to history, which is made `historyHold` after the
    /// first of them came, or now if there are `heldCapacity`. After a write that failed the next is
    /// made in its time, or sooner if there are more than `keptCapacity`, since each try can hold the
    /// main actor for `heldWait`.
    private func hold(_ changes: [ConnectionStore.Change]) {
        guard !changes.isEmpty, !hasStopped else { return }
        heldChanges += changes
        if isWriteFailing {
            if heldChanges.count > Self.keptCapacity, isRetryDue { writeHistory() }
        } else if heldChanges.count >= Self.heldCapacity {
            writeHistory()
        } else {
            scheduleWrite()
        }
    }

    private var isRetryDue: Bool { lastTry.map { $0.duration(to: .now) >= Self.retryPause } ?? true }

    private func scheduleWrite() {
        guard heldWrite == nil else { return }
        heldWrite = Task { [weak self, historyHold] in
            try? await Task.sleep(for: historyHold)
            guard !Task.isCancelled else { return }
            self?.writeHistory()
        }
    }

    /// Writes what is held to history, in one transaction (`ConnectionStore.write`), waiting
    /// `seconds` for another process that holds the database. When the database fails, all of it
    /// stays held, in order, for a write `historyHold` later, and `historyNotice` says why until one
    /// succeeds. Where a page is damaged each change is made by itself. A change that fails for a
    /// reason of its own, damage included, is not tried again: the log says how many there were, and
    /// `historyNotice` too when one of them was a connection's row.
    func writeHistory(waiting seconds: TimeInterval = heldWait) {
        heldWrite?.cancel()
        heldWrite = nil
        guard !heldChanges.isEmpty, !hasStopped else { return }
        // A lock or a full disk that one try met may be over by the next, but not at once.
        let isRetry = isWriteFailing && isRetryDue
        var (done, leftOut, failure): (Int, [ConnectionStore.LeftOut], Error?) = (0, [], nil)
        do {
            leftOut = try store.write(heldChanges, waiting: seconds)
            done = heldChanges.count
        } catch where AppDatabase.isDamage(error) {
            (done, leftOut, failure) = store.writeApart(heldChanges, waiting: seconds)
        } catch {
            failure = error
        }
        lastTry = .now
        if let last = leftOut.last {
            Log.app.error("\(leftOut.count) connection history changes could not be made, the last with: \(last.error, privacy: .public)")
        }
        let rowless = leftOut.last { heldChanges[$0.change].isOpening }
        heldChanges.removeFirst(done)
        isWriteFailing = failure != nil
        if let failure {
            Log.app.error("writing \(self.heldChanges.count) connection history changes failed: \(failure, privacy: .public)")
            if isRetry { dropOldest() }
            scheduleWrite()
        }
        let unsaved = (failure ?? rowless?.error).map(AppDatabase.reason)
        if historyUnsaved != unsaved { historyUnsaved = unsaved }
        if unreportedLosses > 0 {
            Log.app.error("dropped the \(self.unreportedLosses) oldest connection history changes: more were waiting to be written than are kept")
            unreportedLosses = 0
        }
    }

    /// Drops the oldest changes past `keptCapacity`. A connection whose opening is dropped gets no
    /// row, and its later changes, found by key, would land on one an earlier connection left open:
    /// that one is ended first, as the opening would have.
    private func dropOldest() {
        let excess = heldChanges.count - Self.keptCapacity
        guard excess > 0 else { return }
        let dropped = heldChanges.prefix(excess)
        heldChanges.removeFirst(excess)
        unreportedLosses += dropped.count { if case .endEarlier = $0 { false } else { true } }
        let closing = Set(heldChanges.compactMap { if case .close(let key, _, _) = $0 { key } else { nil } })
        var rowless: Set<String> = []
        for change in dropped {
            switch change {
            case .open(let record): rowless.insert(record.key)
            case .endEarlier(let keys): rowless.formUnion(keys)
            default: break
            }
        }
        rowless = rowless.filter { tracker.live[$0] != nil || closing.contains($0) }
        if !rowless.isEmpty { heldChanges.insert(.endEarlier(keys: Array(rowless)), at: 0) }
    }
}

private extension ConnectionStore.Change {
    var isOpening: Bool { if case .open = self { true } else { false } }
}
