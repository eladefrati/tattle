import Foundation

/// What the sniffer found out about where a connection goes.
struct ConnectionName: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case destination
        /// The name is a relay's ingress; the destination is hidden inside (ADR-0001).
        case relay
        /// The name is an Encrypted Client Hello cover; the real name is encrypted.
        case hidden
    }

    var name: String
    var source: NameSource
    var kind: Kind

    /// The kind a knowledge-base rule for the name implies.
    static func kind(forCategory category: String?) -> Kind {
        switch category {
        case "relay": .relay
        case "ech-cover": .hidden
        default: .destination
        }
    }
}

/// What the sniffer concluded about a flow: a name, or why there is none.
enum NameOutcome: Equatable, Sendable {
    case named(ConnectionName)
    case unnamed(FlowEvent.Reason)

    var name: ConnectionName? {
        if case .named(let name) = self { return name }
        return nil
    }

    var reason: FlowEvent.Reason? {
        if case .unnamed(let reason) = self { return reason }
        return nil
    }
}

/// Outcomes by flow key, waiting for or already attached to a connection. One can arrive
/// before the socket table shows the connection or after; either way it is here when the
/// other side turns up, and forgotten once nothing claimed it for a while, or once
/// `capacity` newer ones have arrived.
struct PendingNames: Equatable, Sendable {
    static let keepFor: TimeInterval = 300
    /// The most outcomes held, the most openings, and the most accepted connections. Every
    /// flow the sniffer reports adds one of each of the first two, whether or not a connection
    /// ever claims it; past this many the oldest quarter goes, an open connection's among them.
    static let capacity = 4096

    /// Each flow's outcome, when it arrived, and when the flow opened.
    private var names: [String: (outcome: NameOutcome, at: Date, openedAt: Date)] = [:]
    /// When each flow's opened event arrived.
    private var opened: [String: Date] = [:]
    /// When each flow's accepted event arrived. A flow is in one of the two at most: the
    /// later event is the connection now on its four-tuple.
    private var accepted: [String: Date] = [:]

    init() {}

    static func == (a: PendingNames, b: PendingNames) -> Bool {
        a.names.keys == b.names.keys && a.names.allSatisfy { b.names[$0.key]?.outcome == $0.value.outcome }
    }

    mutating func set(_ outcome: NameOutcome, for flowKey: String, at date: Date, openedAt: Date) {
        names[flowKey] = (outcome, date, openedAt)
        if names.count > Self.capacity { names = Self.newest(names) { $0.at } }
    }

    /// The newest three quarters of `capacity`, so that the sort is paid once in a quarter
    /// of a capacity's arrivals.
    private static func newest<Value>(_ entries: [String: Value], at: (Value) -> Date) -> [String: Value] {
        let kept = entries.sorted { at($0.value) > at($1.value) }.prefix(capacity * 3 / 4)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    func outcome(for flowKey: String) -> NameOutcome? { names[flowKey]?.outcome }

    /// The outcome that is this connection's: its flow's, unless the flow opened after the
    /// connection was first seen, which makes the outcome a later connection's on the same
    /// four-tuple (`ConnectionStore.isConnection`).
    func outcome(for connection: Connection) -> NameOutcome? {
        guard let held = names[connection.flowKey],
              ConnectionStore.isConnection(isUDP: connection.proto == .udp, firstSeen: connection.firstSeen, isOpen: connection.isOpen, openedAt: held.openedAt) else { return nil }
        return held.outcome
    }

    /// Whether this Mac was just seen opening the flow, its outbound SYN or QUIC Initial.
    /// Anything older was an earlier connection on the same four-tuple.
    func openingSeen(_ flowKey: String, at now: Date) -> Bool {
        opened[flowKey].map { now.timeIntervalSince($0) < ConnectionStore.openedSlack } ?? false
    }

    /// Whether this Mac was just seen answering a peer that opened the flow, its SYN-ACK.
    func acceptedSeen(_ flowKey: String, at now: Date) -> Bool {
        accepted[flowKey].map { now.timeIntervalSince($0) < ConnectionStore.openedSlack } ?? false
    }

    /// Takes in the sniffer's events and returns the outcomes among them, in order, with when
    /// their flow opened, for the caller to put on rows and history. That is the start the
    /// outcome carries, not when an opened event arrived here: one may never arrive, and the
    /// one held may be an earlier connection's. `kind` says what a name from a given source
    /// is. An opened flow, or one a peer opened, drops what its key held: that was an earlier
    /// connection on a reused local port.
    mutating func apply(_ events: [FlowEvent], at date: Date, kind: (String, NameSource) -> ConnectionName.Kind) -> [(flow: FlowKey, outcome: NameOutcome, openedAt: Date)] {
        var outcomes: [(flow: FlowKey, outcome: NameOutcome, openedAt: Date)] = []
        for event in events {
            let outcome: NameOutcome
            switch event.kind {
            case .opened:
                names[event.key.text] = nil
                accepted[event.key.text] = nil
                opened[event.key.text] = date
                if opened.count > Self.capacity { opened = Self.newest(opened) { $0 } }
                continue
            case .accepted:
                names[event.key.text] = nil
                opened[event.key.text] = nil
                accepted[event.key.text] = date
                if accepted.count > Self.capacity { accepted = Self.newest(accepted) { $0 } }
                continue
            case .named(let text, let source):
                outcome = .named(ConnectionName(name: text, source: source, kind: kind(text, source)))
            case .unnamed(let reason):
                outcome = .unnamed(reason)
            }
            let openedAt = Date(timeIntervalSince1970: event.start)
            set(outcome, for: event.key.text, at: date, openedAt: openedAt)
            outcomes.append((event.key, outcome, openedAt))
        }
        return outcomes
    }

    mutating func prune(now: Date, keeping open: Set<String>) {
        names = names.filter { open.contains($0.key) || now.timeIntervalSince($0.value.at) < Self.keepFor }
        opened = opened.filter { open.contains($0.key) || now.timeIntervalSince($0.value) < Self.keepFor }
        accepted = accepted.filter { open.contains($0.key) || now.timeIntervalSince($0.value) < Self.keepFor }
    }

    var count: Int { names.count }
    var openingCount: Int { opened.count }
    var acceptedCount: Int { accepted.count }
}
