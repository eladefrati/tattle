import Foundation

/// Which packet named a connection, in order of preference (ADR-0001). The first three are
/// the program's own word: the server it asked for, which nothing checks against the
/// address it connected to, so `text` says who said it.
enum NameSource: String, Sendable {
    /// The server name in a TLS ClientHello over TCP.
    case sni
    /// The same, inside a decrypted QUIC Initial packet.
    case quic
    /// The Host header of a plaintext HTTP request.
    case http
    /// Only a DNS reply seen earlier named the address: a fallback, and ambiguous
    /// wherever one address serves many names.
    case dns

    var text: String {
        switch self {
        case .sni: "what the program asked for in its TLS handshake"
        case .quic: "what the program asked for in its QUIC handshake"
        case .http: "what the program asked for in its HTTP request"
        case .dns: "a DNS reply for the address"
        }
    }
}

/// A flow as the socket table also sees it: protocol, local port and peer. The pid is the
/// socket table's to add.
struct FlowKey: Hashable, Sendable {
    let proto: Packet.Proto
    let localPort: UInt16
    let remote: IPAddress
    let remotePort: UInt16

    /// The join key shared with `Connection.flowKey`.
    var text: String { "\(proto == .tcp ? "tcp" : "udp")/\(localPort)>\(remote.text):\(remotePort)" }
}

struct FlowEvent: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// A connection just started: the moment to read the socket table for its owner.
        case opened
        /// This Mac answered a peer's SYN with its SYN-ACK: the peer opened the connection.
        case accepted
        case named(String, NameSource)
        /// Nothing more can name this flow, and why: what the spike could not tell apart.
        case unnamed(Reason)
    }

    enum Reason: Equatable, Sendable {
        /// The first bytes were neither a TLS record nor an HTTP request.
        case notHandshake
        /// A segment arrived out of order before the handshake was complete.
        case gap
        /// A ClientHello without a valid server name, an HTTP request without a Host header,
        /// or a handshake too large to buffer.
        case noServerName
        /// An HTTP request whose Host header is not a host name: an address, or a value
        /// `HostName` refuses.
        case noHostName
        case quic(QUIC.Failure)
        /// No handshake within the window: no payload, or one that never completed.
        case timeout
        /// Too many newer flows opened before this one's handshake was read, and it was
        /// dropped to stay within `flowCapacity`.
        case evicted
        /// The packet capture stopped or reopened (a stop, a restart, the default route moving,
        /// a failed read) before this flow's handshake was read.
        case captureEnded

        /// Stored in history as the name source of an unnamed connection.
        static let codePrefix = "none:"

        var code: String {
            switch self {
            case .notHandshake: Self.codePrefix + "not-handshake"
            case .gap: Self.codePrefix + "gap"
            case .noServerName: Self.codePrefix + "no-server-name"
            case .noHostName: Self.codePrefix + "no-host-name"
            case .quic(let failure): Self.codePrefix + "quic-" + failure.rawValue
            case .timeout: Self.codePrefix + "timeout"
            case .evicted: Self.codePrefix + "evicted"
            case .captureEnded: Self.codePrefix + "capture-ended"
            }
        }

        var text: String {
            switch self {
            case .notHandshake: "the connection did not start with a TLS or HTTP handshake"
            case .gap: "part of the handshake was missed"
            case .noServerName: "the handshake carried no server name"
            case .noHostName: "the HTTP request's Host header was not a host name"
            case .quic(.unsupportedVersion): "a QUIC version Tattle cannot read"
            case .quic: "the QUIC handshake could not be read"
            case .timeout: "no complete handshake came in the connection's first \(Int(FlowNamer.finalizeAfter)) seconds"
            case .evicted: "too many connections opened at once for Tattle to follow this one"
            case .captureEnded: "the packet capture stopped or restarted before this connection's handshake was read"
            }
        }
    }

    var key: FlowKey
    var kind: Kind
    /// When the flow's opening was captured, or this Mac's answer to a peer's, in seconds
    /// since 1970. An outcome carries it as its opened event does, so it is the flow's
    /// whether or not that event arrives.
    var start: Double
}

/// Turns captured packets into names for connections, and says which connections a peer
/// opened. Keeps, per flow, only the handshake bytes until a name is found or ruled out, and
/// of this Mac's DNS queries what their replies are matched by, until the reply or ten
/// seconds; keeps no packet contents otherwise.
struct FlowNamer: Sendable {
    /// A wire name must arrive within this long, or the DNS map is consulted.
    static let dnsFallbackAfter = 3.0
    /// A flow still unnamed this long after it opened, or after its SYN was last sent again,
    /// is given up on and its buffers freed.
    static let finalizeAfter = 20.0
    /// A flow not seen for this long is forgotten; a later packet with the same
    /// addresses is a new connection.
    static let idleAfter = 120.0
    static let dnsRemembered = 3600.0
    /// The most DNS answers remembered; the oldest goes first.
    static let dnsCapacity = 4096
    /// The most flows tracked; the one that started first goes.
    static let flowCapacity = 4096
    /// The most handshake bytes buffered for one flow, TCP or QUIC.
    static let bufferLimit = 16_384
    /// The most Initials read from one datagram. Each is a key derivation and a decryption,
    /// and a datagram has room for dozens of the smallest; what follows these is not read.
    static let initialsPerDatagram = 4
    /// How long a reply can answer a DNS query this Mac sent (ADR-0006). A query older than
    /// this is dropped at the next `expire`.
    static let queryAwaited = 10.0
    /// The most queries held; the oldest goes first.
    static let queryCapacity = 1024
    /// The most accepted connections reported in a second. A peer decides how many there are,
    /// and can open them faster than their events are handled, at the cost of this Mac's own
    /// flows' events; one past these goes unreported, and the socket table alone says which
    /// side opened it.
    static let acceptedPerSecond = 64

    private struct Flow {
        var start: Double
        var lastSeen: Double
        /// Named from its own packets.
        var named = false
        var dnsTried = false
        /// Named from the DNS map, a stand-in until the wire names it: a later wire name
        /// replaces it, a later failure does not.
        var dnsNamed = false
        /// The stream's first bytes, a TLS handshake or an HTTP request, until they name the
        /// flow or cannot. Nil from then on, and once the stream is known to be neither.
        var tlsBuffer: [UInt8]? = []
        /// The sequence number of the SYN that opened a TCP flow.
        var synSeq: UInt32 = 0
        /// When that SYN was last sent again. The connection was still opening then, so the
        /// wait for its handshake runs from here.
        var synSentAgain: Double?
        /// Given up on because no handshake came in time, which a SYN sent again undoes.
        var timedOut = false
        /// The flow's timeout has been reported. A SYN sent again does not undo that: when
        /// the wait it starts over runs out too, the flow says nothing more.
        var timeoutReported = false
        var nextSeq: UInt32 = 0
        var quicAssembly = QUICAssembly()
        var quicDone = false
        /// The destination connection id of the latest Initial that decrypted.
        var quicDCID: [UInt8]?
        /// Its place in `flowOrder`.
        var serial = 0

        /// Nothing more can come of this flow; packets only refresh lastSeen.
        var finished: Bool { named || (tlsBuffer == nil && quicDone) }
        /// When the wait for the flow's handshake began.
        var awaitedSince: Double { synSentAgain ?? start }
    }

    /// The capture interface's addresses, as the kernel filter has them on a tunnel: the ones
    /// a packet on it can carry as this Mac's. An address of another interface can be another
    /// host's on this link: loopback's fe80::1 is also what many routers answer DNS from, and
    /// a bridge of this Mac's can number the subnet a resolver is on.
    private var local: Set<IPAddress>
    /// The addresses the last check of the interface found replaced: missing, with another
    /// of their family in their place.
    private var replacedAtLastCheck: Set<IPAddress> = []
    /// The addresses held as this Mac's that the checks of the interface no longer find,
    /// each with the time of the last check before the ones that lacked it.
    private var unfoundSince: [IPAddress: Double] = [:]
    /// The time of the last check of the interface.
    private var lastCheck: Double?
    /// How long the checks of the interface lack an address that has nothing in its place
    /// before it is dropped.
    static let addressLostAfter: Double = 60
    private var resolvers: Set<IPAddress>
    /// The capture interface's hardware address, on a link whose frames carry one.
    private var hardwareAddress: [UInt8]?
    /// The interface's gateway answers at a broadcast or multicast hardware address, so what
    /// this Mac sends past the link is addressed to one.
    private var gatewayAtGroupAddress = false
    private var dnsMap = DNSMap()
    /// This Mac's DNS queries still waiting for a reply.
    private var queries = AwaitedQueries()
    private var flows: [FlowKey: Flow] = [:]
    private var flowOrder = ArrivalOrder<FlowKey>()
    /// The second in which accepted connections are being counted, and how many it has had.
    private var acceptedSince = 0.0
    private var acceptedCount = 0

    init(localAddresses: Set<IPAddress>, resolvers: Set<IPAddress>, hardwareAddress: [UInt8]? = nil, gatewayAtGroupAddress: Bool = false) {
        local = localAddresses
        self.resolvers = resolvers
        self.hardwareAddress = hardwareAddress
        self.gatewayAtGroupAddress = gatewayAtGroupAddress
    }

    /// A private Wi-Fi address rotates under an open capture.
    mutating func updateHardwareAddress(_ address: [UInt8]?, gatewayAtGroupAddress: Bool) {
        hardwareAddress = address
        self.gatewayAtGroupAddress = gatewayAtGroupAddress
    }

    /// Addresses change with DHCP leases and network switches.
    mutating func updateLocalAddresses(_ addresses: Set<IPAddress>) {
        guard !addresses.isEmpty else { return }
        local = addresses
        unfoundSince = [:]
    }

    /// Takes a reading of the interface made at one of its checks, at `now` on a clock that
    /// only runs forward. An address the reading has is this Mac's from here on. One it lacks
    /// is not dropped for that, unlike in `updateLocalAddresses`: a reading taken every second
    /// will now and then find the interface with only part of its addresses, as while a lease
    /// is renewed, with none, or with only its link-local one. It is dropped when two checks
    /// in a row lack it and show another address of its family that is not link-local: the
    /// interface is then on another network, where the address it had can be another host's.
    /// With nothing in its place it is dropped once no check has found it for
    /// `addressLostAfter`, at a check that finds the interface with an address: the interface
    /// has lost it, as when its lease ran out, and the network can give it to another host.
    mutating func followLocalAddresses(_ reading: Set<IPAddress>, at now: Double) {
        local.formUnion(reading)
        let replaced = local.filter { address in
            !reading.contains(address) && reading.contains { $0.isV4 == address.isV4 && !$0.isLinkLocal }
        }
        local.subtract(replaced.intersection(replacedAtLastCheck))
        replacedAtLastCheck = replaced.intersection(local)

        let lastFound = lastCheck ?? now
        lastCheck = now
        unfoundSince = Dictionary(uniqueKeysWithValues: local.subtracting(reading).map { ($0, unfoundSince[$0] ?? lastFound) })
        if !reading.isEmpty {
            local.subtract(unfoundSince.filter { now - $0.value >= Self.addressLostAfter }.keys)
        }
    }

    /// The resolvers change with the network, as the addresses do; an empty reading keeps
    /// the old set for the same reason.
    mutating func updateResolvers(_ addresses: Set<IPAddress>) {
        if !addresses.isEmpty { resolvers = addresses }
    }

    /// The addresses held as this Mac's, for the kernel filter that tells direction by them.
    var localAddresses: Set<IPAddress> { local }

    var flowCount: Int { flows.count }
    var dnsCount: Int { dnsMap.count }
    var queryCount: Int { queries.count }
    /// How many queries the namer holds anything of, waiting or not: after an `expire`, the
    /// ones still waiting. For tests.
    var queryTraces: Int { queries.traces }

    /// The packet goes to a public address from one this namer does not know as ours:
    /// the address set is stale, since this Mac sees no other host's traffic. Wi-Fi
    /// reconnecting after a wake drops and re-adds the interface's address, and a refresh
    /// that lands in the gap loses it. The source is usually private (a home network),
    /// so its scope says nothing; the destination's does.
    func endpointsUnknown(_ p: Packet) -> Bool {
        !local.contains(p.src) && !local.contains(p.dst) && !p.dst.isLocalScope
    }

    /// Whether a packet under one of this Mac's addresses came from this Mac. Its IP source
    /// is whatever the sender wrote, and any host on the network can write this Mac's, so
    /// where frames carry a hardware address the frame must come from the interface's own,
    /// which is how the kernel filter tells direction. A link without one (a tunnel) has only
    /// the IP source to go by.
    private func isFromInterface(_ p: Packet) -> Bool {
        guard let hardwareAddress else { return true }
        return p.linkSource.map { $0.elementsEqual(hardwareAddress) } ?? false
    }

    /// Whether this Mac sent a packet that is under one of its addresses. Where frames carry
    /// hardware addresses, one from the interface's own is still not proof: any host on the
    /// link can write that too, and a frame it sends so reaches this Mac only when addressed
    /// to this Mac's own hardware address or to a broadcast or multicast one. This Mac
    /// addresses no frame to itself, and sends to a group address nothing read here (no
    /// connection, no query to a resolver), so a frame addressed that way is not read as
    /// sent (ADR-0006). The exception is a network whose gateway answers at a group address:
    /// there what this Mac sends past the link is addressed to one, and is read. The kernel
    /// filter drops such a frame first; this holds when none is installed.
    private func isSent(_ p: Packet) -> Bool {
        guard let hardwareAddress else { return true }
        guard isFromInterface(p), let destination = p.linkDestination, let first = destination.first else { return false }
        return (gatewayAtGroupAddress || first & 0x01 == 0) && !destination.elementsEqual(hardwareAddress)
    }

    /// The packet is under one of this Mac's addresses and from a hardware address this namer
    /// does not hold: another host's, or the interface's own since it changed.
    func hardwareSourceUnknown(_ p: Packet) -> Bool {
        local.contains(p.src) && !isFromInterface(p)
    }

    mutating func observe(_ p: Packet, at ts: Double) -> [FlowEvent] {
        // No link carries a loopback address, and the capture is on the default route's
        // interface, never on loopback: a packet from one is nobody's, a local resolver's least.
        guard !p.src.isLoopback else { return [] }
        // Under this Mac's address but from another host: neither sent nor a reply to it.
        let outbound = local.contains(p.src)
        guard !outbound || isSent(p) else { return [] }
        if p.proto == .udp && p.srcPort == 53 && !outbound {
            // Only an answer to a query this Mac sent may name addresses (ADR-0006): from
            // the resolver that was asked, to the port that asked, under the query's id and
            // repeating its question. Any host on the network can write a resolver's address
            // on a reply, so one that answers nothing is dropped on its first two bytes,
            // before it is parsed. A reply comes from another host: a frame from the
            // interface's own hardware address carries none, and the kernel filter drops it.
            let fromOwnHardware = hardwareAddress != nil && isFromInterface(p)
            if !fromOwnHardware, resolvers.contains(p.src), local.contains(p.dst), let id = DNS.transactionID(p.payload) {
                let key = AwaitedQueries.Key(resolver: p.src, port: p.dstPort, id: id)
                if queries.awaits(key, sentAfter: ts - Self.queryAwaited), let reply = DNS.parseReply(p.payload),
                   queries.take(key, asking: reply.question) {
                    for address in reply.addresses { dnsMap.insert(reply.name, for: address, at: ts) }
                }
            }
            return []
        }
        if p.proto == .udp && p.dstPort == 53 && outbound {
            // This Mac's query to one of its resolvers, held until its reply comes or it is
            // too old for one. It opens no flow, whatever its bytes look like: a query's id
            // can pass for a QUIC header.
            if resolvers.contains(p.dst), let query = DNS.parseQuery(p.payload) {
                queries.insert(query.question, for: AwaitedQueries.Key(resolver: p.dst, port: p.srcPort, id: query.id), at: ts)
            }
            return []
        }
        // This Mac's SYN-ACK: a peer opened the connection. Read before the peer's scope is,
        // since a peer that connects in is on this network as often as not. It is no flow of
        // this Mac's: nothing is kept of it, and nothing will name it.
        if outbound, p.proto == .tcp, p.tcpFlags & 0x12 == 0x12, !local.contains(p.dst) {
            if !(acceptedSince...acceptedSince + 1).contains(ts) {
                acceptedSince = ts
                acceptedCount = 0
            }
            guard acceptedCount < Self.acceptedPerSecond else { return [] }
            acceptedCount += 1
            return [FlowEvent(key: FlowKey(proto: .tcp, localPort: p.srcPort, remote: p.dst, remotePort: p.dstPort), kind: .accepted, start: ts)]
        }
        guard outbound, !p.dst.isLocalScope, !local.contains(p.dst) else { return [] }

        let key = FlowKey(proto: p.proto, localPort: p.srcPort, remote: p.dst, remotePort: p.dstPort)
        switch p.proto {
        case .tcp:
            let syn = p.tcpFlags & 0x02 != 0 && p.tcpFlags & 0x10 == 0
            var events: [FlowEvent] = []
            // A SYN under the number of the one that opened the flow is that SYN sent again,
            // not a new connection: it opens nothing, the flow keeps its start and what it
            // has read, and any data it carries is placed below as any segment's is.
            let sentAgain = syn && flows[key]?.synSeq == p.tcpSeq
            if syn, !sentAgain {
                events = start(Flow(start: ts, lastSeen: ts, synSeq: p.tcpSeq, nextSeq: p.tcpSeq &+ 1, quicDone: true), for: key)
                events.append(FlowEvent(key: key, kind: .opened, start: ts))
            }
            guard var flow = flows[key] else { return events }
            flow.lastSeen = ts
            defer { flows[key] = flow }
            // The connection is still opening: macOS sends a SYN again for over a minute,
            // further apart each time. None of its stream has passed but what a SYN carried,
            // so the wait for the handshake starts over, and a flow given up on for the wait
            // is read again from the stream's start.
            if sentAgain {
                flow.synSentAgain = ts
                if flow.timedOut {
                    flow.timedOut = false
                    flow.tlsBuffer = []
                    flow.nextSeq = p.tcpSeq &+ 1
                }
            }
            guard !flow.finished, !p.payload.isEmpty else { return events }
            // A SYN takes a sequence number of its own, and with TCP Fast Open carries the
            // stream's first bytes after it.
            let seq = syn ? p.tcpSeq &+ 1 : p.tcpSeq
            // Only bytes that continue the stream extend the buffer. A segment that starts
            // ahead of them is a gap, which ends buffering rather than risk a shifted parse.
            // One that starts behind is a retransmit: its bytes already read are dropped, and
            // any past them are taken, since data resent is not always cut where it was first
            // (a server that refuses a SYN's data gets it again from the start). The stream
            // advances by the segment's length on the wire, captured or not.
            let behind = flow.nextSeq &- seq
            guard behind < 0x8000_0000 else {
                flow.tlsBuffer = nil
                return flow.dnsNamed ? events : events + [FlowEvent(key: key, kind: .unnamed(.gap), start: flow.start)]
            }
            let length = p.payload.count + p.uncaptured
            guard Int(behind) < length else { return events }
            flow.nextSeq = seq &+ UInt32(length)
            let fresh = p.payload.dropFirst(Int(behind))
            // New bytes none of which were captured say nothing yet; the cut is told below.
            switch fresh.isEmpty ? .pending : inspectTCP(&flow, payload: fresh) {
            case .named(let name, let source):
                flow.named = true
                return events + [FlowEvent(key: key, kind: .named(name, source), start: flow.start)]
            case .unnamed(let reason):
                return flow.dnsNamed ? events : events + [FlowEvent(key: key, kind: .unnamed(reason), start: flow.start)]
            case .pending:
                // The server name has not come, and the rest of this segment was cut by
                // the snap length: what holds the name was not captured, so say so now.
                guard p.uncaptured > 0, flow.tlsBuffer != nil else { return events }
                flow.tlsBuffer = nil
                return flow.dnsNamed ? events : events + [FlowEvent(key: key, kind: .unnamed(.gap), start: flow.start)]
            }
        case .udp:
            let datagram = Array(p.payload)
            var events: [FlowEvent] = []
            if var flow = flows[key], !(flow.finished && Self.startsNewConnection(datagram, after: flow)) {
                flow.lastSeen = ts
                flows[key] = flow
            } else {
                // Only a client Initial starts a flow: a QUIC connection whose first packet
                // seen is a short one was open before capture began and has no ClientHello left.
                guard QUIC.mayBeClientInitial(datagram) else { return [] }
                events = start(Flow(start: ts, lastSeen: ts, tlsBuffer: nil), for: key)
                events.append(FlowEvent(key: key, kind: .opened, start: ts))
            }
            guard var flow = flows[key], !flow.finished, QUIC.mayBeClientInitial(datagram) else { return events }
            switch inspectUDP(&flow, datagram: datagram) {
            case .named(let name, _):
                flow.named = true
                events.append(FlowEvent(key: key, kind: .named(name, .quic), start: flow.start))
            case .unnamed(let reason):
                if !flow.dnsNamed { events.append(FlowEvent(key: key, kind: .unnamed(reason), start: flow.start)) }
            case .pending:
                break
            }
            flows[key] = flow
            return events
        }
    }

    /// Tracks a new flow, or a new connection on a key, past `flowCapacity` at the cost of
    /// the flow that started first.
    private mutating func start(_ flow: Flow, for key: FlowKey) -> [FlowEvent] {
        var flow = flow
        flow.serial = flowOrder.append(key)
        flows[key] = flow
        var events: [FlowEvent] = []
        while flows.count > Self.flowCapacity, let oldest = flowOrder.oldest(in: flows, serial: { $0.serial }) {
            if var evicted = flows[oldest], !evicted.finished, let event = giveUp(on: &evicted, at: oldest, reason: .evicted) {
                events.append(event)
            }
            flows[oldest] = nil
            flowOrder.removeOldest()
        }
        flowOrder.sweep(capacity: Self.flowCapacity, in: flows, serial: { $0.serial })
        return events
    }

    private enum Inspection {
        case named(String, NameSource)
        case unnamed(FlowEvent.Reason)
        case pending
    }

    private func inspectTCP(_ flow: inout Flow, payload: ArraySlice<UInt8>) -> Inspection {
        guard var buffer = flow.tlsBuffer else { return .pending }
        buffer.append(contentsOf: payload)
        // The stream's first byte says which it can be: a TLS record, or a request's method.
        guard buffer.first == 0x16 else {
            switch HTTP.request(buffer[...]) {
            case .request(let request):
                flow.tlsBuffer = nil
                return request.host.map { .named($0, .http) } ?? .unnamed(request.hasHostHeader ? .noHostName : .noServerName)
            case .notRequest:
                flow.tlsBuffer = nil
                return .unnamed(.notHandshake)
            case .needMore:
                flow.tlsBuffer = buffer
                return .pending
            }
        }
        switch TLS.clientHelloFromRecords(buffer) {
        case .hello(let sni):
            flow.tlsBuffer = nil
            return sni.map { .named($0, .sni) } ?? .unnamed(.noServerName)
        case .notClientHello:
            flow.tlsBuffer = nil
            return .unnamed(.notHandshake)
        case .needMore:
            guard buffer.count < Self.bufferLimit else {
                flow.tlsBuffer = nil
                return .unnamed(.noServerName)
            }
            flow.tlsBuffer = buffer
            return .pending
        }
    }

    /// A client Initial that opens under its own connection id, a different one from the
    /// flow's: a new connection on a reused port, as a SYN is over TCP. The client's later
    /// Initials carry the id the server chose, which the keys do not derive from.
    private static func startsNewConnection(_ datagram: [UInt8], after flow: Flow) -> Bool {
        guard QUIC.mayBeClientInitial(datagram),
              case .success(let initial) = QUIC.parseInitial(datagram, at: 0) else { return false }
        return initial.dcid != flow.quicDCID
    }

    private func inspectUDP(_ flow: inout Flow, datagram: [UInt8]) -> Inspection {
        var offset = 0
        var read = 0
        while offset < datagram.count, datagram[offset] & 0x80 != 0, read < Self.initialsPerDatagram {
            read += 1
            switch QUIC.parseInitial(datagram, at: offset) {
            case .success(let initial):
                flow.quicDCID = initial.dcid
                flow.quicAssembly.add(initial.chunks)
                offset = initial.nextOffset
                if flow.quicAssembly.overLimit {
                    flow.quicDone = true
                    flow.quicAssembly = QUICAssembly()
                    return .unnamed(.noServerName)
                }
                switch TLS.clientHello(flow.quicAssembly.stream) {
                case .hello(let sni):
                    flow.quicDone = true
                    flow.quicAssembly = QUICAssembly()
                    return sni.map { .named($0, .quic) } ?? .unnamed(.noServerName)
                case .notClientHello:
                    // As over TCP: what it starts with is not a handshake, and no wait changes that.
                    flow.quicDone = true
                    flow.quicAssembly = QUICAssembly()
                    return .unnamed(.notHandshake)
                case .needMore:
                    break
                }
            case .failure(.unsupportedVersion) where offset == 0:
                // Not a version whose Initial can be read; nothing more will come of it. Only
                // the datagram's first packet says so: bytes after an Initial that was read
                // are not the connection's version.
                flow.quicDone = true
                flow.quicAssembly = QUICAssembly()
                return .unnamed(.quic(.unsupportedVersion))
            case .failure:
                // A later Initial may still complete the handshake; the timeout reports
                // the failure if none does.
                return .pending
            }
        }
        return .pending
    }

    /// Time-driven work: the DNS fallback for flows nothing else named, giving up on old
    /// ones, forgetting idle ones and stale DNS answers.
    mutating func expire(now: Double) -> [FlowEvent] {
        var events: [FlowEvent] = []
        for (key, var flow) in flows {
            if !flow.named, !flow.dnsTried, now - flow.start >= Self.dnsFallbackAfter {
                flow.dnsTried = true
                if let name = dnsMap[key.remote] {
                    flow.dnsNamed = true
                    events.append(FlowEvent(key: key, kind: .named(name, .dns), start: flow.start))
                }
            }
            if !flow.named, !flow.finished, now - flow.awaitedSince >= Self.finalizeAfter {
                flow.timedOut = true
                if let event = giveUp(on: &flow, at: key, reason: .timeout), !flow.timeoutReported { events.append(event) }
                flow.timeoutReported = true
            }
            if now - flow.lastSeen >= Self.idleAfter {
                flows[key] = nil
            } else {
                flows[key] = flow
            }
        }
        dnsMap.forget(arrivedBy: now - Self.dnsRemembered)
        queries.forget(sentBy: now - Self.queryAwaited)
        return events
    }

    /// The capture this namer reads is over: every flow still waiting for its handshake is
    /// given up on, as at a timeout.
    mutating func endCapture() -> [FlowEvent] {
        var events: [FlowEvent] = []
        for (key, var flow) in flows where !flow.finished {
            if let event = giveUp(on: &flow, at: key, reason: .captureEnded) { events.append(event) }
            flows[key] = flow
        }
        return events
    }

    private func giveUp(on flow: inout Flow, at key: FlowKey, reason: FlowEvent.Reason) -> FlowEvent? {
        flow.tlsBuffer = nil
        flow.quicDone = true
        flow.quicAssembly = QUICAssembly()
        if !flow.dnsTried, let name = dnsMap[key.remote] {
            flow.dnsTried = true
            flow.dnsNamed = true
            return FlowEvent(key: key, kind: .named(name, .dns), start: flow.start)
        }
        return flow.dnsNamed ? nil : FlowEvent(key: key, kind: .unnamed(reason), start: flow.start)
    }
}

/// DNS answers by address, kept past `FlowNamer.dnsCapacity` and until older than
/// `FlowNamer.dnsRemembered`, the oldest going first.
private struct DNSMap {
    private var entries: [IPAddress: (name: String, at: Double, serial: Int)] = [:]
    private var order = ArrivalOrder<IPAddress>()

    var count: Int { entries.count }

    subscript(address: IPAddress) -> String? { entries[address]?.name }

    mutating func insert(_ name: String, for address: IPAddress, at ts: Double) {
        entries[address] = (name, ts, order.append(address))
        while entries.count > FlowNamer.dnsCapacity { dropOldest(arrivedBy: nil) }
        order.sweep(capacity: FlowNamer.dnsCapacity, in: entries, serial: { $0.serial })
    }

    mutating func forget(arrivedBy cutoff: Double) {
        while dropOldest(arrivedBy: cutoff) {}
    }

    /// Removes the oldest answer, if it arrived by `cutoff` (or at all, for nil). False when
    /// nothing was removed.
    @discardableResult
    private mutating func dropOldest(arrivedBy cutoff: Double?) -> Bool {
        guard let address = order.oldest(in: entries, serial: { $0.serial }) else { return false }
        if let cutoff, entries[address]!.at > cutoff { return false }
        entries[address] = nil
        order.removeOldest()
        return true
    }
}

/// DNS queries this Mac sent and has no reply to yet, by what a reply must repeat: who was
/// asked, from which port, under which id, and the question. A query is here for that match
/// alone, and never more of them than `FlowNamer.queryCapacity`, the oldest going first. Its
/// reply takes its question out; `forget` drops the ones older than `FlowNamer.queryAwaited`
/// and what the order still lists of any that are gone, so nothing of a query outlasts the
/// first `forget` after its reply or its time.
private struct AwaitedQueries {
    struct Key: Hashable, Sendable {
        let resolver: IPAddress
        let port: UInt16
        let id: UInt16
    }

    private var entries: [Key: (question: DNS.Question, at: Double, serial: Int)] = [:]
    private var order = ArrivalOrder<Key>()

    var count: Int { entries.count }
    /// The queries the order lists, the ones gone since the last `forget` among them.
    var traces: Int { order.count }

    mutating func insert(_ question: DNS.Question, for key: Key, at ts: Double) {
        entries[key] = (question, ts, order.append(key))
        while entries.count > FlowNamer.queryCapacity { dropOldest(sentBy: nil) }
        order.sweep(capacity: FlowNamer.queryCapacity, in: entries, serial: { $0.serial })
    }

    /// Whether a query is waiting under `key`, sent after `cutoff`: asked before the reply
    /// is parsed, so a reply nobody is waiting for costs one lookup.
    func awaits(_ key: Key, sentAfter cutoff: Double) -> Bool {
        entries[key].map { $0.at > cutoff } ?? false
    }

    /// Takes the query under `key` out if `question` is what it asked. A reply to another
    /// question leaves it waiting for its own.
    mutating func take(_ key: Key, asking question: DNS.Question) -> Bool {
        guard entries[key]?.question == question else { return false }
        entries[key] = nil
        return true
    }

    mutating func forget(sentBy cutoff: Double) {
        while dropOldest(sentBy: cutoff) {}
        // The order keeps a query's resolver, port and id after its reply took it out, and
        // after it was dropped above until the list is next cut down.
        order.sweep(capacity: 0, in: entries, serial: { $0.serial })
    }

    /// Removes the oldest query, if it was sent by `cutoff` (or at all, for nil). False when
    /// nothing was removed.
    @discardableResult
    private mutating func dropOldest(sentBy cutoff: Double?) -> Bool {
        guard let key = order.oldest(in: entries, serial: { $0.serial }) else { return false }
        if let cutoff, entries[key]!.at > cutoff { return false }
        entries[key] = nil
        order.removeOldest()
        return true
    }
}

/// Keys in the order they arrived, so the oldest can go first without a sort. A key that
/// arrives again is appended anew; its earlier place is left behind, recognized by the
/// serial its owner keeps with the entry, and skipped.
private struct ArrivalOrder<Key: Hashable & Sendable>: Sendable {
    private var places: [(key: Key, serial: Int)] = []
    private var head = 0
    private var serial = 0

    /// The places held, stale ones and ones already passed among them.
    var count: Int { places.count }

    /// Appends `key`, returning the serial for the owner to keep with its entry.
    mutating func append(_ key: Key) -> Int {
        serial += 1
        places.append((key, serial))
        return serial
    }

    /// One key arriving over and over leaves only stale places behind; sweeps them once
    /// they outnumber the capacity twice over.
    mutating func sweep<Value>(capacity: Int, in entries: [Key: Value], serial: (Value) -> Int) {
        guard places.count - head > 2 * capacity else { return }
        places = places[head...].filter { place in entries[place.key].map(serial) == place.serial }
        head = 0
    }

    /// The oldest key still in `entries`, skipping stale places on the way.
    mutating func oldest<Value>(in entries: [Key: Value], serial: (Value) -> Int) -> Key? {
        while head < places.count {
            let place = places[head]
            if entries[place.key].map(serial) == place.serial { return place.key }
            advance()
        }
        return nil
    }

    /// Drops the place `oldest` returned.
    mutating func removeOldest() {
        advance()
    }

    private mutating func advance() {
        head += 1
        if head >= places.count / 2 {
            places.removeFirst(head)
            head = 0
        }
    }
}
