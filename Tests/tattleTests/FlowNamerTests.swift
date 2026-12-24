import XCTest
@testable import tattle

final class FlowNamerTests: XCTestCase {
    private let me = IPAddress(bytes: [192, 168, 1, 5])
    private let peer = IPAddress(bytes: [17, 253, 144, 10])
    private let resolver = IPAddress(bytes: [192, 168, 1, 1])
    private let t0 = 1_700_000_000.0

    private func namer() -> FlowNamer { FlowNamer(localAddresses: [me], resolvers: [resolver]) }

    private func tcp(from src: IPAddress? = nil, to dst: IPAddress? = nil, port: UInt16 = 443, flags: UInt8, seq: UInt32, _ payload: [UInt8] = []) -> Packet {
        Packet(src: src ?? me, dst: dst ?? peer, srcPort: 50000, dstPort: port, proto: .tcp, tcpFlags: flags, tcpSeq: seq, payload: payload[...])
    }

    private func udp(from src: IPAddress? = nil, to dst: IPAddress? = nil, srcPort: UInt16 = 50000, dstPort: UInt16 = 443, _ payload: [UInt8]) -> Packet {
        Packet(src: src ?? me, dst: dst ?? peer, srcPort: srcPort, dstPort: dstPort, proto: .udp, tcpFlags: 0, tcpSeq: 0, payload: payload[...])
    }

    /// This Mac's SYN-ACK says a peer opened the connection, wherever the peer is. It is no
    /// flow of this Mac's. A peer decides how many there are, so a second tells of no more
    /// than `acceptedPerSecond`.
    func testThisMacsSYNACKSaysAPeerOpenedTheConnection() {
        var n = namer()
        let lan = IPAddress(bytes: [192, 168, 1, 20])
        func accepted(_ remote: IPAddress, _ port: UInt16, at start: Double) -> FlowEvent {
            FlowEvent(key: FlowKey(proto: .tcp, localPort: 50000, remote: remote, remotePort: port), kind: .accepted, start: start)
        }
        XCTAssertEqual(n.observe(tcp(to: lan, port: 51000, flags: 0x12, seq: 1), at: t0), [accepted(lan, 51000, at: t0)], "a peer on this network")
        XCTAssertEqual(n.observe(tcp(to: peer, port: 51000, flags: 0x12, seq: 1), at: t0), [accepted(peer, 51000, at: t0)], "a peer on the internet")
        XCTAssertEqual(n.observe(tcp(to: lan, port: 51000, flags: 0x12, seq: 1), at: t0 + 1), [accepted(lan, 51000, at: t0 + 1)], "sent again")
        XCTAssertEqual(n.flowCount, 0)
        XCTAssertEqual(n.observe(tcp(from: lan, to: me, port: 50000, flags: 0x12, seq: 1), at: t0), [], "a peer's SYN-ACK answers this Mac")
        XCTAssertEqual(n.observe(tcp(to: me, port: 51000, flags: 0x12, seq: 1), at: t0), [], "to this Mac's own address")

        var told = 0
        for port in 0..<UInt16(2 * FlowNamer.acceptedPerSecond) { told += n.observe(tcp(to: lan, port: 52000 + port, flags: 0x12, seq: 1), at: t0 + 10).count }
        XCTAssertEqual(told, FlowNamer.acceptedPerSecond, "no more in one second")
        XCTAssertEqual(n.observe(tcp(flags: 0x02, seq: 1000), at: t0 + 10), [FlowEvent(key: tcpKey, kind: .opened, start: t0 + 10)], "this Mac's own flows are told as before")
        XCTAssertEqual(n.observe(tcp(to: lan, port: 60000, flags: 0x12, seq: 1), at: t0 + 11.5), [accepted(lan, 60000, at: t0 + 11.5)], "the next second's are told")
    }

    private var tcpKey: FlowKey { FlowKey(proto: .tcp, localPort: 50000, remote: peer, remotePort: 443) }
    private var udpKey: FlowKey { FlowKey(proto: .udp, localPort: 50000, remote: peer, remotePort: 443) }

    private var clientHelloRecord: [UInt8] {
        let hello = SnifferParserTests.rfcClientHello
        return [0x16, 0x03, 0x01, UInt8(hello.count >> 8), UInt8(hello.count & 0xff)] + hello
    }

    private var dnsReply: Packet {
        var bytes: [UInt8] = [0x12, 0x34, 0x81, 0x80, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00]
        bytes += [3, 0x63, 0x64, 0x6e, 7, 0x65, 0x78, 0x61, 0x6d, 0x70, 0x6c, 0x65, 3, 0x6e, 0x65, 0x74, 0, 0x00, 0x01, 0x00, 0x01]
        bytes += [0xc0, 0x0c, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3c, 0x00, 0x04] + peer.bytes
        return udp(from: resolver, to: me, srcPort: 53, dstPort: 60000, bytes)
    }

    /// The query a reply answers, as this Mac sent it: the reply's id and question, from the
    /// address and port the reply goes to, to port 53 of the host it comes from.
    static func query(answeredBy reply: Packet) -> Packet {
        let bytes = Array(reply.payload)
        var end = 12
        while bytes[end] != 0 { end += 1 + Int(bytes[end]) }
        let message = bytes[0..<2] + [0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0] + bytes[12..<(end + 5)]
        return Packet(src: reply.dst, dst: reply.src, srcPort: reply.dstPort, dstPort: 53, proto: .udp, tcpFlags: 0, tcpSeq: 0, payload: message[...])
    }

    /// This Mac asks, and `reply` answers.
    private func answer(_ reply: Packet, _ n: inout FlowNamer, at time: Double) {
        _ = n.observe(Self.query(answeredBy: reply), at: time)
        _ = n.observe(reply, at: time)
    }

    func testTCPHandshakeOverTwoSegmentsNamesTheFlow() {
        var n = namer()
        XCTAssertEqual(n.observe(tcp(flags: 0x02, seq: 1000), at: t0), [FlowEvent(key: tcpKey, kind: .opened, start: t0)])
        let record = clientHelloRecord
        let first = Array(record.prefix(40)), second = Array(record.dropFirst(40))
        XCTAssertEqual(n.observe(tcp(flags: 0x18, seq: 1001, first), at: t0 + 0.01), [])
        XCTAssertEqual(n.observe(tcp(flags: 0x18, seq: 1001, first), at: t0 + 0.02), [], "a retransmit is dropped")
        XCTAssertEqual(n.observe(tcp(flags: 0x18, seq: 1001 + UInt32(first.count), second), at: t0 + 0.03),
                       [FlowEvent(key: tcpKey, kind: .named("example.com", .sni), start: t0)])
        XCTAssertEqual(n.observe(tcp(flags: 0x18, seq: 5000, [1, 2, 3]), at: t0 + 1), [], "a named flow emits nothing more")
        XCTAssertEqual(n.expire(now: t0 + 10), [], "no DNS fallback once the wire named it")
    }

    func testGapEndsBufferingAndSegmentsWithoutASYNAreIgnored() {
        var n = namer()
        XCTAssertEqual(n.observe(tcp(flags: 0x18, seq: 7, clientHelloRecord), at: t0), [], "no SYN seen: not a flow Tattle watches")
        _ = n.observe(tcp(flags: 0x02, seq: 1000), at: t0)
        let record = clientHelloRecord
        _ = n.observe(tcp(flags: 0x18, seq: 1001, Array(record.prefix(50))), at: t0)
        XCTAssertEqual(n.observe(tcp(flags: 0x18, seq: 1001 + 60, Array(record.dropFirst(60))), at: t0),
                       [FlowEvent(key: tcpKey, kind: .unnamed(.gap), start: t0)], "a gap: parsing a shifted stream would be wrong")
        XCTAssertEqual(n.observe(tcp(flags: 0x18, seq: 1001 + 50, Array(record.dropFirst(50))), at: t0), [], "buffering ended, even for the missing piece")
    }

    /// A handshake segment cut at the snap length before the server name cannot be
    /// completed: it says so at once instead of waiting out the timeout, and a later
    /// in-order segment is placed by the segment's length on the wire, not by what was
    /// captured. One cut after the name is named: the rest of the hello is not needed.
    func testASegmentCutByTheSnapLengthEndsBuffering() {
        var n = namer()
        _ = n.observe(tcp(flags: 0x02, seq: 1000), at: t0)
        var cut = tcp(flags: 0x18, seq: 1001, Array(clientHelloRecord.prefix(60)))
        cut.uncaptured = clientHelloRecord.count - 60
        XCTAssertEqual(n.observe(cut, at: t0 + 0.01), [FlowEvent(key: tcpKey, kind: .unnamed(.gap), start: t0)])
        XCTAssertEqual(n.observe(tcp(flags: 0x18, seq: 1001 + UInt32(clientHelloRecord.count), [1, 2, 3]), at: t0 + 0.02), [], "no second gap")
        XCTAssertEqual(n.expire(now: t0 + FlowNamer.finalizeAfter), [], "already answered")

        var whole = namer()
        _ = whole.observe(tcp(flags: 0x02, seq: 1000), at: t0)
        var tail = tcp(flags: 0x18, seq: 1001, clientHelloRecord + [0x17, 3, 3, 0, 10])
        tail.uncaptured = 2000
        XCTAssertEqual(whole.observe(tail, at: t0 + 0.01), [FlowEvent(key: tcpKey, kind: .named("example.com", .sni), start: t0)], "the hello itself was captured whole")

        // A hello of 2,500 bytes sent as one segment, of which the capture keeps what fits
        // in its snap length beside 66 bytes of headers.
        let captured = Int(CaptureFilter.snapLength) - 66
        for (before, expected) in [(1200, FlowEvent.Kind.named("example.com", .sni)), (2300, .unnamed(.gap))] {
            let hello = SnifferParserTests.clientHello(sni: Array("example.com".utf8), before: before, after: 2400 - before)
            let record = [0x16, 0x03, 0x01, UInt8(hello.count >> 8), UInt8(hello.count & 0xff)] + hello
            var large = namer()
            _ = large.observe(tcp(flags: 0x02, seq: 1000), at: t0)
            var segment = tcp(flags: 0x18, seq: 1001, Array(record.prefix(captured)))
            segment.uncaptured = record.count - captured
            XCTAssertEqual(large.observe(segment, at: t0 + 0.01), [FlowEvent(key: tcpKey, kind: expected, start: t0)], "the name \(before) bytes into the extensions")
        }
    }

    /// A hello larger than one segment is named from the segment that holds the name, so a
    /// later segment that is lost or out of order costs nothing.
    func testAHelloOverTwoSegmentsIsNamedFromTheOneThatHoldsTheName() {
        let hello = SnifferParserTests.clientHello(sni: Array("example.com".utf8), before: 100, after: 1800)
        let record = [0x16, 0x03, 0x01, UInt8(hello.count >> 8), UInt8(hello.count & 0xff)] + hello
        var n = namer()
        _ = n.observe(tcp(flags: 0x02, seq: 1000), at: t0)
        XCTAssertEqual(n.observe(tcp(flags: 0x18, seq: 1001, Array(record.prefix(1460))), at: t0 + 0.01),
                       [FlowEvent(key: tcpKey, kind: .named("example.com", .sni), start: t0)])
        XCTAssertEqual(n.observe(tcp(flags: 0x18, seq: 1001 + 1460 + 500, [1, 2, 3]), at: t0 + 0.02), [], "the rest never came in order")

        // The same over QUIC, where such a hello spans two Initials.
        var q = namer()
        let piece = Array(hello.prefix(1000))
        let frame: [UInt8] = [0x06, 0x00, 0x40 | UInt8(piece.count >> 8), UInt8(piece.count & 0xff)] + piece
        XCTAssertEqual(q.observe(udp(SnifferParserTests.sealInitial(frame)), at: t0).last?.kind, .named("example.com", .quic))
    }

    /// TCP Fast Open: the SYN carries the first bytes of the stream, and what follows is
    /// numbered after them.
    func testAHelloInTheSYNNamesTheFlow() {
        let record = clientHelloRecord
        let opened = FlowEvent(key: tcpKey, kind: .opened, start: t0)
        let named = FlowEvent(key: tcpKey, kind: .named("example.com", .sni), start: t0)

        var whole = namer()
        XCTAssertEqual(whole.observe(tcp(flags: 0x02, seq: 1000, record), at: t0), [opened, named], "opened first, then named")
        XCTAssertEqual(whole.observe(tcp(flags: 0x18, seq: 1001 + UInt32(record.count), [0x17, 3, 3, 0, 1, 0]), at: t0 + 0.1), [], "what follows is no gap")

        var split = namer()
        XCTAssertEqual(split.observe(tcp(flags: 0x02, seq: 1000, Array(record.prefix(40))), at: t0), [opened])
        XCTAssertEqual(split.observe(tcp(flags: 0x18, seq: 1041, Array(record.dropFirst(40))), at: t0 + 0.1), [named], "the rest continues the SYN's bytes")

        // A server that did not take the SYN's data gets it again after the handshake.
        var resent = namer()
        XCTAssertEqual(resent.observe(tcp(flags: 0x02, seq: 1000, Array(record.prefix(40))), at: t0), [opened])
        XCTAssertEqual(resent.observe(tcp(flags: 0x18, seq: 1001, Array(record.prefix(30))), at: t0 + 0.1), [], "bytes already held are not taken twice")
        XCTAssertEqual(resent.observe(tcp(flags: 0x18, seq: 1001, record), at: t0 + 0.2), [named], "only the bytes past them are new")
        XCTAssertEqual(resent.observe(tcp(flags: 0x18, seq: 1001 + UInt32(record.count), [0x17, 3, 3, 0, 1, 0]), at: t0 + 0.3), [], "and the stream goes on from their end")

        // Bytes resent that reach past what was captured of them are new bytes cut off.
        var overlap = namer()
        _ = overlap.observe(tcp(flags: 0x02, seq: 1000), at: t0)
        _ = overlap.observe(tcp(flags: 0x18, seq: 1001, Array(record.prefix(40))), at: t0)
        var longer = tcp(flags: 0x18, seq: 1001, Array(record.prefix(40)))
        longer.uncaptured = record.count - 40
        XCTAssertEqual(overlap.observe(longer, at: t0 + 0.1), [FlowEvent(key: tcpKey, kind: .unnamed(.gap), start: t0)])

        // A SYN sent again without its data opens nothing, and the data comes after it.
        var again = namer()
        XCTAssertEqual(again.observe(tcp(flags: 0x02, seq: 1000, Array(record.prefix(40))), at: t0), [opened])
        XCTAssertEqual(again.observe(tcp(flags: 0x02, seq: 1000), at: t0 + 1), [])
        XCTAssertEqual(again.observe(tcp(flags: 0x18, seq: 1001, record), at: t0 + 1.1), [named])

        // A SYN cut by the snap length before the name says so, as any segment does.
        var cut = namer()
        var syn = tcp(flags: 0x02, seq: 1000, Array(record.prefix(40)))
        syn.uncaptured = record.count - 40
        XCTAssertEqual(cut.observe(syn, at: t0), [opened, FlowEvent(key: tcpKey, kind: .unnamed(.gap), start: t0)])

        var http = namer()
        let key = FlowKey(proto: .tcp, localPort: 50000, remote: peer, remotePort: 80)
        XCTAssertEqual(http.observe(tcp(port: 80, flags: 0x02, seq: 1, Array("GET / HTTP/1.1\r\nHost: example.org\r\n\r\n".utf8)), at: t0),
                       [FlowEvent(key: key, kind: .opened, start: t0), FlowEvent(key: key, kind: .named("example.org", .http), start: t0)])
    }

    /// A SYN that gets no answer is sent again under its sequence number. That is the same
    /// connection: it opens nothing, what the flow has read stands, and the flow is still the
    /// one the first SYN opened. The wait for its handshake runs from the latest one. A SYN
    /// under another number is a new connection.
    func testASYNSentAgainIsTheSameConnection() {
        let record = clientHelloRecord
        let opened = FlowEvent(key: tcpKey, kind: .opened, start: t0)
        let named = FlowEvent(key: tcpKey, kind: .named("example.com", .sni), start: t0)

        var whole = namer()
        XCTAssertEqual(whole.observe(tcp(flags: 0x02, seq: 1000, record), at: t0), [opened, named])
        XCTAssertEqual(whole.observe(tcp(flags: 0x02, seq: 1000), at: t0 + 1), [], "sent again without its data")
        XCTAssertEqual(whole.observe(tcp(flags: 0x18, seq: 1001 + UInt32(record.count), [0x17, 3, 3, 0, 1, 0]), at: t0 + 1.1), [], "what follows is no gap")

        var part = namer()
        XCTAssertEqual(part.observe(tcp(flags: 0x02, seq: 1000, Array(record.prefix(40))), at: t0), [opened])
        XCTAssertEqual(part.observe(tcp(flags: 0x02, seq: 1000), at: t0 + 1), [])
        XCTAssertEqual(part.observe(tcp(flags: 0x18, seq: 1041, Array(record.dropFirst(40))), at: t0 + 1.1), [named], "the bytes read from the first one are kept")

        var unanswered = namer()
        XCTAssertEqual(unanswered.observe(tcp(flags: 0x02, seq: 1000), at: t0), [opened])
        for second in [1.0, 3, 7, 15] { XCTAssertEqual(unanswered.observe(tcp(flags: 0x02, seq: 1000), at: t0 + second), []) }
        XCTAssertEqual(unanswered.expire(now: t0 + FlowNamer.finalizeAfter), [], "it was still opening 5 s ago")
        XCTAssertEqual(unanswered.expire(now: t0 + 15 + FlowNamer.finalizeAfter), [FlowEvent(key: tcpKey, kind: .unnamed(.timeout), start: t0)],
                       "counted from the last SYN, for the flow the first one opened")

        var reused = namer()
        XCTAssertEqual(reused.observe(tcp(flags: 0x02, seq: 1000, record), at: t0), [opened, named])
        XCTAssertEqual(reused.observe(tcp(flags: 0x02, seq: 9000), at: t0 + 1), [FlowEvent(key: tcpKey, kind: .opened, start: t0 + 1)], "another number: a new connection on the port")
        XCTAssertEqual(reused.observe(tcp(flags: 0x18, seq: 9001, record), at: t0 + 1.1), [FlowEvent(key: tcpKey, kind: .named("example.com", .sni), start: t0 + 1)])
    }

    /// A server slow to answer has the SYN sent again for over a minute, further apart each
    /// time. Whenever the answer comes, the handshake that follows names the flow the first
    /// SYN opened: also after a wait between two SYNs so long that the flow was given up on.
    func testAConnectionWhoseSYNIsAnsweredLateIsNamed() {
        let record = clientHelloRecord
        let opened = FlowEvent(key: tcpKey, kind: .opened, start: t0)
        let named = FlowEvent(key: tcpKey, kind: .named("example.com", .sni), start: t0)
        let timedOut = FlowEvent(key: tcpKey, kind: .unnamed(.timeout), start: t0)
        let sentAgain: [Double] = [1, 2, 3, 4, 5, 7, 11, 19, 35, 67]

        /// What the namer says up to the handshake that follows the SYN sent at `answered`,
        /// with the flows expired once a second.
        func events(answered: Double) -> [FlowEvent] {
            var n = namer()
            var events = n.observe(tcp(flags: 0x02, seq: 1000), at: t0)
            for second in stride(from: 1.0, through: answered, by: 1) {
                if sentAgain.contains(second) { events += n.observe(tcp(flags: 0x02, seq: 1000), at: t0 + second) }
                events += n.expire(now: t0 + second + 0.5)
            }
            return events + n.observe(tcp(flags: 0x18, seq: 1001, record), at: t0 + answered + 0.6)
        }
        XCTAssertEqual(events(answered: 19), [opened, named])
        XCTAssertEqual(events(answered: 35), [opened, named], "16 s after the SYN before it, and 35 s after the first")
        XCTAssertEqual(events(answered: 67), [opened, timedOut, named], "given up on 20 s after the SYN at 35 s, and read again from the one at 67 s")

        // What a SYN sent again has read again is the stream from its start.
        var early = namer()
        _ = early.observe(tcp(flags: 0x02, seq: 1000, Array(record.prefix(40))), at: t0)
        XCTAssertEqual(early.expire(now: t0 + FlowNamer.finalizeAfter), [timedOut])
        XCTAssertEqual(early.observe(tcp(flags: 0x02, seq: 1000), at: t0 + 30), [])
        XCTAssertEqual(early.observe(tcp(flags: 0x18, seq: 1001, record), at: t0 + 30.1), [named])

        // A flow given up on for another reason stays so: the SYN sent again says nothing new of its stream.
        var other = namer()
        let ssh = FlowKey(proto: .tcp, localPort: 50000, remote: peer, remotePort: 22)
        XCTAssertEqual(other.observe(tcp(port: 22, flags: 0x02, seq: 1, Array("SSH-2.0-OpenSSH\r\n".utf8)), at: t0),
                       [FlowEvent(key: ssh, kind: .opened, start: t0), FlowEvent(key: ssh, kind: .unnamed(.notHandshake), start: t0)])
        XCTAssertEqual(other.observe(tcp(port: 22, flags: 0x02, seq: 1, Array("SSH-2.0-OpenSSH\r\n".utf8)), at: t0 + 1), [])
        XCTAssertEqual(other.expire(now: t0 + 1 + FlowNamer.finalizeAfter), [], "and it is not given up on twice")
    }

    /// A SYN sent again after its flow was given up on starts the wait for the handshake
    /// over. When that wait runs out too, the flow has said already that it timed out, and
    /// says it once: a handshake that comes later still names it.
    func testAFlowReadAgainFromASYNSentAgainReportsItsTimeoutOnce() {
        let timedOut = FlowEvent(key: tcpKey, kind: .unnamed(.timeout), start: t0)
        var n = namer()
        _ = n.observe(tcp(flags: 0x02, seq: 1000), at: t0)
        XCTAssertEqual(n.expire(now: t0 + FlowNamer.finalizeAfter), [timedOut])
        XCTAssertEqual(n.observe(tcp(flags: 0x02, seq: 1000), at: t0 + 35), [])
        XCTAssertEqual(n.expire(now: t0 + 35 + FlowNamer.finalizeAfter), [], "the second wait ran out, and the timeout is not said again")
        XCTAssertEqual(n.observe(tcp(flags: 0x02, seq: 1000), at: t0 + 67), [])
        XCTAssertEqual(n.expire(now: t0 + 67 + FlowNamer.finalizeAfter), [], "nor after the third")
        XCTAssertEqual(n.observe(tcp(flags: 0x02, seq: 1000), at: t0 + 131), [])
        XCTAssertEqual(n.observe(tcp(flags: 0x18, seq: 1001, clientHelloRecord), at: t0 + 131.1),
                       [FlowEvent(key: tcpKey, kind: .named("example.com", .sni), start: t0)], "the flow is still read after each")
    }

    func testNotAHandshakeAndTimeoutAreReported() {
        var n = namer()
        _ = n.observe(tcp(port: 22, flags: 0x02, seq: 1), at: t0)
        let ssh = FlowKey(proto: .tcp, localPort: 50000, remote: peer, remotePort: 22)
        XCTAssertEqual(n.observe(tcp(port: 22, flags: 0x18, seq: 2, Array("SSH-2.0-OpenSSH\r\n".utf8)), at: t0), [FlowEvent(key: ssh, kind: .unnamed(.notHandshake), start: t0)])
        XCTAssertEqual(n.observe(tcp(port: 22, flags: 0x18, seq: 19, [1, 2, 3]), at: t0 + 1), [], "reported once")

        _ = n.observe(tcp(flags: 0x02, seq: 1), at: t0)
        XCTAssertEqual(n.expire(now: t0 + FlowNamer.finalizeAfter), [FlowEvent(key: tcpKey, kind: .unnamed(.timeout), start: t0)], "no payload ever came")
        XCTAssertEqual(n.expire(now: t0 + FlowNamer.finalizeAfter + 1), [], "once")
    }

    func testHTTPHostNamesAPlaintextFlow() {
        var n = namer()
        _ = n.observe(tcp(port: 80, flags: 0x02, seq: 1), at: t0)
        let key = FlowKey(proto: .tcp, localPort: 50000, remote: peer, remotePort: 80)
        XCTAssertEqual(n.observe(tcp(port: 80, flags: 0x18, seq: 2, Array("GET / HTTP/1.1\r\nHost: example.org\r\n\r\n".utf8)), at: t0),
                       [FlowEvent(key: key, kind: .named("example.org", .http), start: t0)])
    }

    /// A request's headers can end in a later segment than they start in. A Host line counts
    /// once its line end has come, and a request has no Host header only once its headers
    /// have ended without one, or run past `HTTP.headLimit`.
    func testAnHTTPRequestOverSeveralSegmentsIsReadWhole() {
        let key = FlowKey(proto: .tcp, localPort: 50000, remote: peer, remotePort: 80)
        let named = FlowEvent(key: key, kind: .named("example.com", .http), start: t0)
        /// What each segment of a request, sent in order, makes the namer say.
        func events(_ segments: [String], cutAfterLast uncaptured: Int = 0) -> [[FlowEvent]] {
            var n = namer()
            _ = n.observe(tcp(port: 80, flags: 0x02, seq: 1), at: t0)
            var seq: UInt32 = 2
            return segments.enumerated().map { index, text in
                var segment = tcp(port: 80, flags: 0x18, seq: seq, Array(text.utf8))
                if index == segments.count - 1 { segment.uncaptured = uncaptured }
                seq += UInt32(text.utf8.count + segment.uncaptured)
                return n.observe(segment, at: t0 + 0.01)
            }
        }

        XCTAssertEqual(events(["GET / HTTP/1.1\r\nHost: exam", "ple.com\r\n\r\n"]), [[], [named]], "the Host line cut by its segment")
        XCTAssertEqual(events(["GET / HTTP/1.1\r\nHost: example.com\r", "\nAccept: */*\r\n\r\n"]), [[], [named]], "cut inside the line end")
        XCTAssertEqual(events(["GET / HTTP/1.1\r\nAccept: */*\r\n", "Host: example.com\r\n\r\n"]), [[], [named]], "the Host line in the second segment")
        XCTAssertEqual(events(["GET / HT", "TP/1.1\r\nHost: example.com\r\n"]), [[], [named]], "the request line cut")
        XCTAssertEqual(events(["GET / HTTP/1.1\r\nHost: example.com\r\nAccept: */*"]), [[named]], "a whole Host line needs no more")
        XCTAssertEqual(events(["GET / HTTP/1.1\r\nAccept: */*\r\n", "\r\nHost: example.com\r\n"]),
                       [[], [FlowEvent(key: key, kind: .unnamed(.noServerName), start: t0)]], "the headers ended without one")
        XCTAssertEqual(events(["GET / HTTP/1.1\r\nHost: exam"], cutAfterLast: 9),
                       [[FlowEvent(key: key, kind: .unnamed(.gap), start: t0)]], "the rest of the line was not captured")

        let filler = "X-Filler: " + String(repeating: "a", count: 1014) + "\r\n"
        XCTAssertEqual(events(["GET / HTTP/1.1\r\n" + filler, filler + "Host: example.com\r\n\r\n"]),
                       [[], [FlowEvent(key: key, kind: .unnamed(.noServerName), start: t0)]], "no Host line in the first \(HTTP.headLimit) bytes")

        var late = namer()
        _ = late.observe(tcp(port: 80, flags: 0x02, seq: 1), at: t0)
        XCTAssertEqual(late.observe(tcp(port: 80, flags: 0x18, seq: 2, Array("GET / HTTP/1.1\r\nHost: exam".utf8)), at: t0), [])
        XCTAssertEqual(late.expire(now: t0 + FlowNamer.finalizeAfter), [FlowEvent(key: key, kind: .unnamed(.timeout), start: t0)], "the rest never came")
    }

    private func tlsOutcome(_ sni: [UInt8]) -> FlowEvent.Kind? {
        var n = namer()
        _ = n.observe(tcp(flags: 0x02, seq: 1), at: t0)
        let hello = SnifferParserTests.clientHello(sni: sni)
        return n.observe(tcp(flags: 0x18, seq: 2, [0x16, 0x03, 0x01, UInt8(hello.count >> 8), UInt8(hello.count & 0xff)] + hello), at: t0).first?.kind
    }

    private func httpOutcome(_ host: [UInt8]) -> FlowEvent.Kind? {
        var n = namer()
        _ = n.observe(tcp(port: 80, flags: 0x02, seq: 1), at: t0)
        return n.observe(tcp(port: 80, flags: 0x18, seq: 2, Array("GET / HTTP/1.1\r\nHost: ".utf8) + host + Array("\r\n\r\n".utf8)), at: t0).first?.kind
    }

    private func quicOutcome(_ sni: [UInt8]) -> FlowEvent.Kind? {
        var n = namer()
        let hello = SnifferParserTests.clientHello(sni: sni)
        let frame: [UInt8] = [0x06, 0x00, 0x40 | UInt8(hello.count >> 8), UInt8(hello.count & 0xff)] + hello
        return n.observe(udp(SnifferParserTests.sealInitial(frame)), at: t0).last?.kind
    }

    /// A name off the wire is a host name or nothing: the sender picks every byte of it.
    func testNamesThatFailValidationLeaveTheFlowUnnamed() {
        for (shape, name) in SnifferParserTests.rejectedNames {
            XCTAssertEqual(tlsOutcome(name), .unnamed(.noServerName), "SNI with \(shape)")
            XCTAssertEqual(quicOutcome(name), .unnamed(.noServerName), "QUIC SNI with \(shape)")
            // A Host header is one line: a CR or LF in it ends the header instead.
            guard !name.contains(0x0d), !name.contains(0x0a), shape != "a port outside a Host header" else { continue }
            XCTAssertEqual(httpOutcome(name), .unnamed(.noHostName), "Host with \(shape)")
        }
        XCTAssertEqual(httpOutcome(Array("example.org:x".utf8)), .unnamed(.noHostName), "a port that is not a number")
        XCTAssertEqual(httpOutcome(Array("93.184.216.34".utf8)), .unnamed(.noHostName), "an address: the request did carry a Host header")
        XCTAssertEqual(FlowEvent.Reason.noHostName.text, "the HTTP request's Host header was not a host name")
        var headless = namer()
        _ = headless.observe(tcp(port: 80, flags: 0x02, seq: 1), at: t0)
        XCTAssertEqual(headless.observe(tcp(port: 80, flags: 0x18, seq: 2, Array("GET / HTTP/1.0\r\n\r\n".utf8)), at: t0).first?.kind,
                       .unnamed(.noServerName), "a request without a Host header")
        XCTAssertEqual(tlsOutcome(Array("Example.COM.".utf8)), .named("example.com", .sni))
        XCTAssertEqual(quicOutcome(Array("Example.COM.".utf8)), .named("example.com", .quic))
        XCTAssertEqual(httpOutcome(Array("Example.ORG:8080".utf8)), .named("example.org", .http), "the port is not part of the name")
    }

    func testQUICInitialNamesTheFlow() {
        var n = namer()
        XCTAssertEqual(n.observe(udp(SnifferParserTests.rfcInitial), at: t0),
                       [FlowEvent(key: udpKey, kind: .opened, start: t0), FlowEvent(key: udpKey, kind: .named("example.com", .quic), start: t0)])
        XCTAssertEqual(n.observe(udp(SnifferParserTests.rfcInitial), at: t0 + 0.1), [], "same connection, already named")
        XCTAssertEqual(n.flowCount, 1)
    }

    /// Any local process can send a sealed Initial whose CRYPTO frame is empty: the keys come
    /// from the packet. It must not hang the capture thread.
    func testASealedInitialWithAnEmptyCryptoFrameReturns() {
        let datagram = SnifferParserTests.sealInitial([0x06, 0x00, 0x00])
        let packet = udp(datagram)
        let start = t0
        let me = self.me
        XCTAssertTrue(SnifferParserTests.returns {
            var n = FlowNamer(localAddresses: [me], resolvers: [])
            _ = n.observe(packet, at: start)
            _ = n.observe(packet, at: start + 0.1)
        }, "observe returned")
    }

    /// A ClientHello that claims to be larger than the TCP buffer cap, sent one Initial at a
    /// time, stops being buffered at the cap, as over TCP.
    func testAQUICHandshakeLargerThanTheCapIsGivenUp() {
        var n = namer()
        let piece = 1000
        var hello: [UInt8] = [1, 0x01, 0x00, 0x00]  // a ClientHello of 64 KB
        hello += [UInt8](repeating: 0x41, count: piece - hello.count)
        var offset = 0
        var events: [FlowEvent] = []
        while offset <= FlowNamer.bufferLimit + piece, !events.contains(where: { $0.kind != .opened }) {
            let data = offset == 0 ? hello : [UInt8](repeating: 0x41, count: piece)
            let frame: [UInt8] = [0x06, 0x80 | UInt8(offset >> 24), UInt8((offset >> 16) & 0xff), UInt8((offset >> 8) & 0xff), UInt8(offset & 0xff),
                                  0x40 | UInt8(piece >> 8), UInt8(piece & 0xff)] + data
            events += n.observe(udp(SnifferParserTests.sealInitial(frame)), at: t0 + Double(offset) / 100_000)
            offset += piece
        }
        XCTAssertEqual(events.last, FlowEvent(key: udpKey, kind: .unnamed(.noServerName), start: t0))
        XCTAssertLessThanOrEqual(offset, FlowNamer.bufferLimit + piece, "given up at the cap")
    }

    /// One datagram has room for dozens of small Initials, each a decryption. Only its first
    /// few are read; what the rest hold can still come in a later datagram.
    func testOnlyTheFirstInitialsOfADatagramAreRead() {
        let cap = FlowNamer.initialsPerDatagram
        let hello = SnifferParserTests.clientHello(sni: Array("example.com".utf8), before: 100, after: 0)
        /// The hello's CRYPTO stream from `first`, ten bytes to an Initial and the rest in the last.
        func datagram(initials count: Int, from first: Int = 0) -> [UInt8] {
            var packets: [UInt8] = []
            for index in first..<(first + count) {
                let last = index == first + count - 1
                let piece = Array(last ? hello[(index * 10)...] : hello[(index * 10)..<(index * 10 + 10)])
                let frame: [UInt8] = [0x06, UInt8(index * 10), 0x40 | UInt8(piece.count >> 8), UInt8(piece.count & 0xff)] + piece
                packets += SnifferParserTests.sealInitial(frame, paddedTo: last ? QUIC.minimumInitialDatagram - packets.count : 0)
            }
            return packets
        }
        let opened = FlowEvent(key: udpKey, kind: .opened, start: t0)
        let named = FlowEvent(key: udpKey, kind: .named("example.com", .quic), start: t0)
        XCTAssertLessThanOrEqual(datagram(initials: cap + 1).count, 1472)

        var within = namer()
        XCTAssertEqual(within.observe(udp(datagram(initials: cap)), at: t0), [opened, named], "\(cap) Initials, the last completing the hello")

        var over = namer()
        XCTAssertEqual(over.observe(udp(datagram(initials: cap + 1)), at: t0), [opened], "one more: the last is not read")
        XCTAssertEqual(over.observe(udp(datagram(initials: 1, from: cap)), at: t0 + 0.01), [named], "the flow still waits for it")
    }

    private func sealedHello(_ sni: String, dcid: [UInt8]) -> [UInt8] {
        let hello = SnifferParserTests.clientHello(sni: Array(sni.utf8))
        return SnifferParserTests.sealInitial([0x06, 0x00, 0x40 | UInt8(hello.count >> 8), UInt8(hello.count & 0xff)] + hello, dcid: dcid)
    }

    /// A client that reuses a local port for a new QUIC connection sends a first Initial with a
    /// new destination connection id: like a SYN over TCP, it starts a new flow. Later Initials
    /// of the same connection carry the id the server chose, which the keys derived from it do
    /// not open, so they do not.
    func testANewInitialOnAFinishedQUICFlowStartsANewFlow() {
        var n = namer()
        _ = n.observe(udp(SnifferParserTests.rfcInitial), at: t0)
        let next = sealedHello("example.org", dcid: [1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(n.observe(udp(next), at: t0 + 30),
                       [FlowEvent(key: udpKey, kind: .opened, start: t0 + 30), FlowEvent(key: udpKey, kind: .named("example.org", .quic), start: t0 + 30)], "after a named flow")
        XCTAssertEqual(n.observe(udp(next), at: t0 + 30.1), [], "the same Initial again")
        var serverChosen = next
        serverChosen[6] ^= 0xff
        XCTAssertEqual(n.observe(udp(serverChosen), at: t0 + 30.2), [], "an Initial its own id does not open")
        XCTAssertEqual(n.flowCount, 1)

        var timedOut = namer()
        _ = timedOut.observe(udp(serverChosen), at: t0)
        _ = timedOut.expire(now: t0 + FlowNamer.finalizeAfter)
        XCTAssertEqual(timedOut.observe(udp(next), at: t0 + 30),
                       [FlowEvent(key: udpKey, kind: .opened, start: t0 + 30), FlowEvent(key: udpKey, kind: .named("example.org", .quic), start: t0 + 30)], "after a flow given up on")
    }

    /// A Retry moves the client to an id the server chose before the handshake is over, and a
    /// ClientHello split over two Initials can finish under it. Only a finished flow restarts
    /// on a new id, so this one is named from both halves.
    func testANewIdOnAPendingQUICFlowDoesNotRestartIt() {
        var n = namer()
        let hello = SnifferParserTests.clientHello(sni: Array("example.org".utf8))
        let half = hello.count / 2
        let rest = hello.count - half
        let first = SnifferParserTests.sealInitial([0x06, 0x00, 0x40 | UInt8(half >> 8), UInt8(half & 0xff)] + hello[..<half],
                                                   dcid: [1, 2, 3, 4, 5, 6, 7, 8])
        let second = SnifferParserTests.sealInitial([0x06, 0x40 | UInt8(half >> 8), UInt8(half & 0xff), 0x40 | UInt8(rest >> 8), UInt8(rest & 0xff)] + hello[half...],
                                                    dcid: [9, 10, 11, 12, 13, 14, 15, 16])
        XCTAssertEqual(n.observe(udp(first), at: t0), [FlowEvent(key: udpKey, kind: .opened, start: t0)], "half a ClientHello")
        XCTAssertEqual(n.observe(udp(second), at: t0 + 0.1), [FlowEvent(key: udpKey, kind: .named("example.org", .quic), start: t0)],
                       "the rest, under the id from the Retry")
        XCTAssertEqual(n.flowCount, 1)
    }

    func testBytesAfterAnInitialDoNotEndTheFlowAsAnotherVersion() {
        var n = namer()
        let hello = SnifferParserTests.clientHello(sni: Array("example.org".utf8))
        let half = hello.count / 2
        let rest = hello.count - half
        let first = SnifferParserTests.sealInitial([0x06, 0x00, 0x40 | UInt8(half >> 8), UInt8(half & 0xff)] + hello[..<half])
        let second = SnifferParserTests.sealInitial([0x06, 0x40 | UInt8(half >> 8), UInt8(half & 0xff), 0x40 | UInt8(rest >> 8), UInt8(rest & 0xff)] + hello[half...])
        XCTAssertEqual(n.observe(udp(first + [0xc0, 0, 0, 0, 2, 0, 0]), at: t0), [FlowEvent(key: udpKey, kind: .opened, start: t0)])
        XCTAssertEqual(n.observe(udp(second), at: t0 + 0.1), [FlowEvent(key: udpKey, kind: .named("example.org", .quic), start: t0)])
    }

    func testAQUICStreamThatIsNoClientHelloEndsAtOnceAsOverTCP() {
        var n = namer()
        let serverHello: [UInt8] = [2, 0, 0, 4, 1, 2, 3, 4]
        let initial = SnifferParserTests.sealInitial([0x06, 0x00, UInt8(serverHello.count)] + serverHello)
        XCTAssertEqual(n.observe(udp(initial), at: t0),
                       [FlowEvent(key: udpKey, kind: .opened, start: t0), FlowEvent(key: udpKey, kind: .unnamed(.notHandshake), start: t0)])
        XCTAssertEqual(n.expire(now: t0 + FlowNamer.finalizeAfter), [], "nothing left to give up on")
    }

    func testShortHeaderDoesNotStartAFlow() {
        var n = namer()
        XCTAssertEqual(n.observe(udp([0x41, 1, 2, 3]), at: t0), [], "a connection open before capture started")
        XCTAssertEqual(n.flowCount, 0)
    }

    func testALongHeaderOfAnotherVersionOpensAFlowItCannotRead() {
        var n = namer()
        var otherVersion = SnifferParserTests.rfcInitial
        otherVersion[4] = 2
        XCTAssertEqual(n.observe(udp(otherVersion), at: t0),
                       [FlowEvent(key: udpKey, kind: .opened, start: t0), FlowEvent(key: udpKey, kind: .unnamed(.quic(.unsupportedVersion)), start: t0)], "opened, but unreadable")
    }

    /// Only what can be a client's first QUIC packet starts a flow: long header with the fixed
    /// bit (0xC0), in a datagram of at least 1200 bytes (RFC 9000 14.1), not to DNS. RTP's
    /// first byte (0x80) and a DNS query whose id has the high bit set would otherwise show as
    /// "a QUIC version Tattle cannot read".
    func testOnlyAClientInitialStartsAUDPFlow() {
        var n = namer()
        var rtp = [UInt8](repeating: 0, count: 1300)
        rtp[0] = 0x80
        XCTAssertEqual(n.observe(udp(dstPort: 5004, rtp), at: t0), [], "RTP version 2")
        XCTAssertEqual(n.observe(udp([0xc3, 0, 0, 0, 1] + [UInt8](repeating: 0, count: 95)), at: t0), [], "too small for a client Initial")
        XCTAssertEqual(n.observe(udp(dstPort: 53, SnifferParserTests.rfcInitial), at: t0), [], "a DNS query, whatever its first byte")
        for (first, type) in [(UInt8(0xd0), "0-RTT"), (0xe0, "Handshake")] {
            XCTAssertEqual(n.observe(udp([first, 0, 0, 0, 1] + [UInt8](repeating: 0, count: 1295)), at: t0), [], "a version 1 \(type) packet")
        }
        XCTAssertEqual(n.flowCount, 0)
    }

    func testDNSFallbackAfterThreeSecondsOnlyWhenNothingElseNamed() {
        var n = namer()
        XCTAssertEqual(n.observe(Self.query(answeredBy: dnsReply), at: t0), [], "a query says nothing")
        XCTAssertEqual(n.observe(dnsReply, at: t0), [], "its reply updates the map and says nothing")
        XCTAssertEqual(n.dnsCount, 1)
        _ = n.observe(tcp(flags: 0x02, seq: 1), at: t0 + 1)
        XCTAssertEqual(n.expire(now: t0 + 3), [], "the wire gets three seconds first")
        XCTAssertEqual(n.expire(now: t0 + 4), [FlowEvent(key: tcpKey, kind: .named("cdn.example.net", .dns), start: t0 + 1)])
        XCTAssertEqual(n.expire(now: t0 + 5), [], "once")
    }

    /// The DNS fallback is a stand-in, not an answer: a handshake that comes after it (late,
    /// as after a wake) names the flow from the wire, and the give-up timeout does not
    /// replace the DNS name with "no complete handshake".
    func testAWireNameAfterTheDNSFallbackReplacesIt() {
        var n = namer()
        answer(dnsReply, &n, at: t0)
        _ = n.observe(tcp(flags: 0x02, seq: 1000), at: t0 + 1)
        XCTAssertEqual(n.expire(now: t0 + 4.5), [FlowEvent(key: tcpKey, kind: .named("cdn.example.net", .dns), start: t0 + 1)])
        XCTAssertEqual(n.observe(tcp(flags: 0x18, seq: 1001, clientHelloRecord), at: t0 + 6),
                       [FlowEvent(key: tcpKey, kind: .named("example.com", .sni), start: t0 + 1)])
        XCTAssertEqual(n.expire(now: t0 + 1 + FlowNamer.finalizeAfter), [])

        var silent = namer()
        answer(dnsReply, &silent, at: t0)
        _ = silent.observe(tcp(flags: 0x02, seq: 1000), at: t0 + 1)
        _ = silent.expire(now: t0 + 4.5)
        XCTAssertEqual(silent.expire(now: t0 + 1 + FlowNamer.finalizeAfter), [], "the DNS name stands")

        var garbage = namer()
        answer(dnsReply, &garbage, at: t0)
        _ = garbage.observe(tcp(flags: 0x02, seq: 1000), at: t0 + 1)
        _ = garbage.expire(now: t0 + 4.5)
        XCTAssertEqual(garbage.observe(tcp(flags: 0x18, seq: 1001, [0x53, 0x53, 0x48]), at: t0 + 6), [], "a failure on the wire does not replace the DNS name")
    }

    /// A DNS reply without compression: `answers` are (owner, type, rdata), type 1 (A) or 5 (CNAME).
    static func dnsMessage(question: String, answers: [(String, UInt16, [UInt8])]) -> [UInt8] {
        func name(_ text: String) -> [UInt8] {
            text.split(separator: ".").flatMap { [UInt8($0.utf8.count)] + Array($0.utf8) } + [0]
        }
        var bytes: [UInt8] = [0x12, 0x34, 0x81, 0x80, 0x00, 0x01, UInt8(answers.count >> 8), UInt8(answers.count & 0xff), 0, 0, 0, 0]
        bytes += name(question) + [0x00, 0x01, 0x00, 0x01]
        for (owner, type, rdata) in answers {
            bytes += name(owner) + [UInt8(type >> 8), UInt8(type & 0xff), 0x00, 0x01, 0, 0, 0, 0x3c, UInt8(rdata.count >> 8), UInt8(rdata.count & 0xff)] + rdata
        }
        return bytes
    }

    private func cname(_ owner: String, _ target: String) -> (String, UInt16, [UInt8]) {
        (owner, 5, target.split(separator: ".").flatMap { [UInt8($0.utf8.count)] + Array($0.utf8) } + [0])
    }

    private func named(after reply: Packet, _ n: inout FlowNamer) -> FlowEvent.Kind? {
        answer(reply, &n, at: t0)
        _ = n.observe(tcp(port: 22, flags: 0x02, seq: 1), at: t0)
        return n.expire(now: t0 + FlowNamer.dnsFallbackAfter).first?.kind
    }

    /// A reply names addresses only when it answers a query this Mac sent (ADR-0006): any
    /// host on the network can write a resolver's address on a reply, and one that saw none
    /// of this Mac's traffic named an arbitrary address www.apple.com.
    func testADNSReplyThatAnswersNoQueryOfThisMacsIsIgnored() {
        func reply(id: UInt16 = 0x1234, question: String = "www.apple.com", type: UInt8 = 1, from source: IPAddress? = nil, port: UInt16 = 60000) -> Packet {
            var bytes = Self.dnsMessage(question: question, answers: [(question, 1, peer.bytes)])
            bytes[0] = UInt8(id >> 8)
            bytes[1] = UInt8(id & 0xff)
            bytes[12 + question.utf8.count + 3] = type
            return udp(from: source ?? resolver, to: me, srcPort: 53, dstPort: port, bytes)
        }
        let second = IPAddress(bytes: [192, 168, 1, 2])
        var n = FlowNamer(localAddresses: [me], resolvers: [resolver, second])
        XCTAssertNil(named(unasked: reply(), &n), "nobody asked")
        XCTAssertEqual(n.dnsCount, 0)

        _ = n.observe(Self.query(answeredBy: reply()), at: t0)
        XCTAssertEqual(n.queryCount, 1)
        for (forged, why) in [(reply(id: 0x1235), "another id"), (reply(port: 60001), "another port"), (reply(from: second), "another resolver"),
                              (reply(question: "www.other.example"), "another name"), (reply(type: 28), "another record type")] {
            _ = n.observe(forged, at: t0 + 0.1)
            XCTAssertEqual(n.dnsCount, 0, "a reply under \(why) than the query's")
            XCTAssertEqual(n.queryCount, 1, "the query still waits for its own reply, after one under \(why)")
        }
        _ = n.observe(reply(), at: t0 + 0.2)
        XCTAssertEqual(n.dnsCount, 1, "its own reply is taken")
        XCTAssertEqual(n.queryCount, 0, "and the query with it")

        // A second reply to the same query is one nobody is waiting for.
        var again = namer()
        answer(reply(question: "first.example"), &again, at: t0)
        var late = Self.dnsMessage(question: "first.example", answers: [("first.example", 1, [203, 0, 113, 9])])
        late[0] = 0x12
        late[1] = 0x34
        _ = again.observe(udp(from: resolver, to: me, srcPort: 53, dstPort: 60000, late), at: t0 + 0.1)
        XCTAssertEqual(again.dnsCount, 1, "the second reply's address is not taken")
    }

    /// Nothing of a query outlasts the pass that follows its reply or its time. The order
    /// the queries are forgotten in lists each one's resolver, port and id, and is cut down
    /// at every pass to the ones still waiting.
    func testNothingOfAQueryIsLeftAfterThePassThatFollowsItsReplyOrItsTime() {
        func reply(to port: UInt16) -> Packet { udp(from: resolver, to: me, srcPort: 53, dstPort: port, Array(dnsReply.payload)) }
        var answered = namer()
        _ = answered.observe(Self.query(answeredBy: reply(to: 60001)), at: t0)
        _ = answered.observe(Self.query(answeredBy: reply(to: 60002)), at: t0 + 1)
        _ = answered.observe(reply(to: 60002), at: t0 + 1.1)
        XCTAssertEqual(answered.dnsCount, 1, "the second query was answered")
        XCTAssertEqual(answered.queryCount, 1, "while the first, older, still waits")
        _ = answered.expire(now: t0 + 2)
        XCTAssertEqual(answered.queryTraces, 1, "the answered one is no longer listed behind it")

        var aged = namer()
        _ = aged.observe(Self.query(answeredBy: reply(to: 60001)), at: t0)
        for port: UInt16 in 60002...60005 { _ = aged.observe(Self.query(answeredBy: reply(to: port)), at: t0 + 5) }
        _ = aged.expire(now: t0 + FlowNamer.queryAwaited)
        XCTAssertEqual(aged.queryCount, 4, "the first is too old, the rest still wait")
        XCTAssertEqual(aged.queryTraces, 4, "and nothing is left of the first")
    }

    /// A query is held for the match and no longer: until its reply, or ten seconds, and
    /// never more than the cap. Only this Mac's queries to its resolvers are held at all.
    func testAQueryIsHeldOnlyUntilItsReplyOrTenSeconds() {
        var n = namer()
        _ = n.observe(Self.query(answeredBy: dnsReply), at: t0)
        XCTAssertEqual(n.queryCount, 1)
        _ = n.expire(now: t0 + FlowNamer.queryAwaited - 1)
        XCTAssertEqual(n.queryCount, 1, "still waiting")
        _ = n.expire(now: t0 + FlowNamer.queryAwaited)
        XCTAssertEqual(n.queryCount, 0, "forgotten unanswered")
        _ = n.observe(dnsReply, at: t0 + FlowNamer.queryAwaited + 1)
        XCTAssertEqual(n.dnsCount, 0, "a reply after that answers nothing")

        // The pass that forgets runs once a second; a reply that beats it is still too late.
        var slow = namer()
        _ = slow.observe(Self.query(answeredBy: dnsReply), at: t0)
        _ = slow.observe(dnsReply, at: t0 + FlowNamer.queryAwaited + 0.5)
        XCTAssertEqual(slow.dnsCount, 0)

        var others = namer()
        let elsewhere = IPAddress(bytes: [9, 9, 9, 9])
        _ = others.observe(Self.query(answeredBy: udp(from: elsewhere, to: me, srcPort: 53, dstPort: 60000, Array(dnsReply.payload))), at: t0)
        XCTAssertEqual(others.queryCount, 0, "a query to a server that is not this Mac's resolver")
        _ = others.observe(Self.query(answeredBy: udp(from: resolver, to: IPAddress(bytes: [192, 168, 1, 6]), srcPort: 53, dstPort: 60000, Array(dnsReply.payload))), at: t0)
        XCTAssertEqual(others.queryCount, 0, "another host's query")
        XCTAssertEqual(others.observe(Self.query(answeredBy: dnsReply), at: t0), [], "a query opens no flow")
        XCTAssertEqual(others.flowCount, 0)

        // On Ethernet a query under this Mac's address from another host's hardware address
        // is not this Mac's, and does not make a reply expected.
        var wired = FlowNamer(localAddresses: [me], resolvers: [resolver], hardwareAddress: [2, 0, 0, 0, 0, 5])
        var forged = Self.query(answeredBy: dnsReply)
        forged.linkSource = [2, 0, 0, 0, 0, 9][...]
        _ = wired.observe(forged, at: t0)
        XCTAssertEqual(wired.queryCount, 0)
        var reply = dnsReply
        reply.linkSource = [2, 0, 0, 0, 0, 9][...]
        _ = wired.observe(reply, at: t0)
        XCTAssertEqual(wired.dnsCount, 0)

        var many = namer()
        func numbered(_ id: Int) -> Packet {
            var bytes = Array(dnsReply.payload)
            bytes[0] = UInt8(id >> 8)
            bytes[1] = UInt8(id & 0xff)
            return udp(from: resolver, to: me, srcPort: 53, dstPort: 60000, bytes)
        }
        let total = FlowNamer.queryCapacity + 10
        for id in 0..<total { _ = many.observe(Self.query(answeredBy: numbered(id)), at: t0 + Double(id) / 1000) }
        XCTAssertEqual(many.queryCount, FlowNamer.queryCapacity, "the oldest go first")
        _ = many.observe(numbered(0), at: t0 + 2)
        XCTAssertEqual(many.dnsCount, 0, "the first query sent is no longer held")
        _ = many.observe(numbered(total - 1), at: t0 + 2)
        XCTAssertEqual(many.dnsCount, 1, "the last one is")
    }

    private func named(unasked reply: Packet, _ n: inout FlowNamer) -> FlowEvent.Kind? {
        _ = n.observe(reply, at: t0)
        _ = n.observe(tcp(port: 22, flags: 0x02, seq: 1), at: t0)
        return n.expire(now: t0 + FlowNamer.dnsFallbackAfter).first?.kind
    }

    /// Only the resolvers this Mac asks may name addresses: a broadcast from any host on the
    /// network named an arbitrary address www.apple.com.
    func testADNSReplyFromAHostThatIsNotAResolverIsIgnored() {
        var n = namer()
        let lanHost = IPAddress(bytes: [192, 168, 1, 20])
        let forged = udp(from: lanHost, to: me, srcPort: 53, dstPort: 60000, Self.dnsMessage(question: "www.apple.com", answers: [("www.apple.com", 1, peer.bytes)]))
        XCTAssertNil(named(after: forged, &n), "from a host that is not a resolver")
        XCTAssertEqual(n.dnsCount, 0)

        var moved = namer()
        moved.updateResolvers([lanHost])
        XCTAssertEqual(named(after: forged, &moved), .named("www.apple.com", .dns), "the resolver set follows the network")
    }

    func testADNSReplyNotAddressedToThisMacIsIgnored() {
        let answer = Self.dnsMessage(question: "www.apple.com", answers: [("www.apple.com", 1, peer.bytes)])
        for destination in [IPAddress(bytes: [192, 168, 1, 255]), IPAddress(bytes: [255, 255, 255, 255]), IPAddress(bytes: [224, 0, 0, 251]), IPAddress(bytes: [192, 168, 1, 6])] {
            var n = namer()
            XCTAssertNil(named(after: udp(from: resolver, to: destination, srcPort: 53, dstPort: 60000, answer), &n), "to \(destination.text)")
            XCTAssertEqual(n.dnsCount, 0)
        }
    }

    /// A reply comes from another host, so a frame from the interface's own hardware address
    /// carries none, whatever addresses it is under. The kernel filter reads such a frame as
    /// sent and drops it; with no filter the namer does the same. A link whose frames carry
    /// no hardware address has nothing to tell by.
    func testADNSReplyInAFrameFromThisMacsOwnHardwareAddressIsIgnored() {
        let own: [UInt8] = [0x02, 0, 0, 0, 0, 0x05], gateway: [UInt8] = [0x02, 0, 0, 0, 0, 0x01]
        func framed(_ packet: Packet, from source: [UInt8], to destination: [UInt8]) -> Packet {
            var packet = packet
            packet.linkSource = source[...]
            packet.linkDestination = destination[...]
            return packet
        }
        var n = FlowNamer(localAddresses: [me], resolvers: [resolver], hardwareAddress: own)
        _ = n.observe(framed(Self.query(answeredBy: dnsReply), from: own, to: gateway), at: t0)
        XCTAssertEqual(n.queryCount, 1)
        for destination in [own, gateway, [UInt8](repeating: 0xff, count: 6)] {
            _ = n.observe(framed(dnsReply, from: own, to: destination), at: t0)
            XCTAssertEqual(n.dnsCount, 0, "to \(destination)")
            XCTAssertEqual(n.queryCount, 1, "the query still waits for its reply")
        }
        _ = n.observe(framed(dnsReply, from: gateway, to: own), at: t0)
        XCTAssertEqual(n.dnsCount, 1, "the resolver's own frame")

        var tunnel = namer()
        answer(dnsReply, &tunnel, at: t0)
        XCTAssertEqual(tunnel.dnsCount, 1, "no hardware addresses on the link")
    }

    /// A site's own authoritative answer could add other services' addresses under its
    /// question name; an address counts only when its record is for the question name or a
    /// CNAME target reached from it.
    func testOnlyRecordsForTheQuestionNameOrItsCNAMEChainCount() {
        var n = namer()
        let site = IPAddress(bytes: [203, 0, 113, 7])
        let reply = Self.dnsMessage(question: "www.site.example", answers: [
            cname("www.site.example", "edge.site.example"),
            ("edge.site.example", 1, site.bytes),
            ("ssh.other.example", 1, peer.bytes),
            cname("unrelated.example", "www.other.example"),
            ("www.other.example", 1, peer.bytes),
        ])
        XCTAssertNil(named(after: udp(from: resolver, to: me, srcPort: 53, dstPort: 60000, reply), &n), "the peer's records are not for the question")
        XCTAssertEqual(n.dnsCount, 1, "the address the chain reached is kept")

        var chain = namer()
        let real = Self.dnsMessage(question: "WWW.Example.com", answers: [
            cname("www.example.com", "a.cdn.example"),
            cname("A.CDN.example", "b.cdn.example"),
            ("b.cdn.example", 1, peer.bytes),
        ])
        XCTAssertEqual(named(after: udp(from: resolver, to: me, srcPort: 53, dstPort: 60000, real), &chain), .named("www.example.com", .dns),
                       "a resolver's reply with a CNAME chain still names, case aside")
    }

    /// Forged replies grew the map without bound (990k entries from 16 MB). Past the cap the
    /// oldest answer goes, and an answer seen again counts as new.
    func testTheDNSMapKeepsTheNewestAnswersUpToItsCapacity() {
        var n = namer()
        func address(_ i: Int) -> IPAddress { IPAddress(bytes: [23, 0, UInt8(i >> 8), UInt8(i & 0xff)]) }
        func reply(_ i: Int) -> Packet {
            udp(from: resolver, to: me, srcPort: 53, dstPort: 60000,
                Self.dnsMessage(question: "h\(i).example", answers: [("h\(i).example", 1, address(i).bytes)]))
        }
        let total = FlowNamer.dnsCapacity + 10
        for i in 0..<total {
            answer(reply(i), &n, at: t0 + Double(i) / 10_000)
            if i == FlowNamer.dnsCapacity / 2 { answer(reply(0), &n, at: t0 + Double(i) / 10_000) }
        }
        XCTAssertEqual(n.dnsCount, FlowNamer.dnsCapacity)
        for (i, port) in [(0, UInt16(1)), (1, 2), (total - 1, 3)] {
            _ = n.observe(Packet(src: me, dst: address(i), srcPort: port, dstPort: 443, proto: .tcp, tcpFlags: 0x02, tcpSeq: 1, payload: []), at: t0 + 1)
        }
        let names = Dictionary(uniqueKeysWithValues: n.expire(now: t0 + 1 + FlowNamer.dnsFallbackAfter).map { ($0.key.localPort, $0.kind) })
        XCTAssertEqual(names[1], .named("h0.example", .dns), "seen again halfway, so not among the oldest")
        XCTAssertNil(names[2], "among the oldest, evicted")
        XCTAssertEqual(names[3], .named("h\(total - 1).example", .dns), "the newest is kept")
    }

    /// Any local process can open flows faster than they go idle, and every SYN to a new port
    /// grew the table. Past the cap the flow that started first goes: by then it has almost
    /// always finished. A restarted flow counts as new.
    func testTheFlowTableKeepsTheNewestFlowsUpToItsCapacity() {
        var n = namer()
        func packet(_ i: Int, flags: UInt8, seq: UInt32, _ payload: [UInt8] = []) -> Packet {
            Packet(src: me, dst: peer, srcPort: UInt16(1000 + i), dstPort: 443, proto: .tcp, tcpFlags: flags, tcpSeq: seq, payload: payload[...])
        }
        let total = FlowNamer.flowCapacity + 10
        for i in 0..<total {
            _ = n.observe(packet(i, flags: 0x02, seq: 1), at: t0 + Double(i) / 10_000)
            if i == FlowNamer.flowCapacity / 2 { _ = n.observe(packet(0, flags: 0x02, seq: 101), at: t0 + Double(i) / 10_000) }
        }
        XCTAssertEqual(n.flowCount, FlowNamer.flowCapacity)
        let named = FlowEvent.Kind.named("example.com", .sni)
        XCTAssertEqual(n.observe(packet(0, flags: 0x18, seq: 102, clientHelloRecord), at: t0 + 1).first?.kind, named, "restarted halfway, so not among the oldest")
        XCTAssertEqual(n.observe(packet(1, flags: 0x18, seq: 2, clientHelloRecord), at: t0 + 1), [], "among the oldest, evicted")
        XCTAssertEqual(n.observe(packet(total - 1, flags: 0x18, seq: 2, clientHelloRecord), at: t0 + 1).first?.kind, named, "the newest is kept")

        var restarted = namer()
        for i in 0..<(3 * FlowNamer.flowCapacity) { _ = restarted.observe(packet(0, flags: 0x02, seq: UInt32(i)), at: t0 + Double(i) / 10_000) }
        XCTAssertEqual(restarted.flowCount, 1)
    }

    func testAFlowEvictedBeforeItWasNamedIsGivenUpOn() {
        var n = namer()
        let unknown = IPAddress(bytes: [203, 0, 113, 7])
        func packet(_ port: UInt16, to dst: IPAddress, flags: UInt8 = 0x02, seq: UInt32 = 1, _ payload: [UInt8] = []) -> Packet {
            Packet(src: me, dst: dst, srcPort: port, dstPort: 443, proto: .tcp, tcpFlags: flags, tcpSeq: seq, payload: payload[...])
        }
        answer(dnsReply, &n, at: t0)
        _ = n.observe(packet(1000, to: peer), at: t0)
        _ = n.observe(packet(1001, to: unknown), at: t0)
        _ = n.observe(packet(1002, to: unknown), at: t0)
        _ = n.observe(packet(1002, to: unknown, flags: 0x18, seq: 2, Array("SSH-2.0-OpenSSH\r\n".utf8)), at: t0)
        for i in 0..<(FlowNamer.flowCapacity - 3) { _ = n.observe(packet(UInt16(2000 + i), to: unknown), at: t0 + 0.5) }

        var events: [FlowEvent] = []
        for i in 0..<3 { events += n.observe(packet(UInt16(9000 + i), to: unknown), at: t0 + 1) }
        XCTAssertEqual(events.filter { $0.kind != .opened }, [
            FlowEvent(key: FlowKey(proto: .tcp, localPort: 1000, remote: peer, remotePort: 443), kind: .named("cdn.example.net", .dns), start: t0),
            FlowEvent(key: FlowKey(proto: .tcp, localPort: 1001, remote: unknown, remotePort: 443), kind: .unnamed(.evicted), start: t0),
        ], "the DNS map's name, else a reason; nothing for the finished one")
        XCTAssertEqual(events.filter { $0.kind == .opened }.count, 3)
        XCTAssertEqual(n.flowCount, FlowNamer.flowCapacity)
    }

    /// The capture ending takes the namer and its flows with it: a stop, a restart, the default
    /// route moving, a failed read. A flow still waiting for its handshake gets what a timeout
    /// gives, or it would keep neither a name nor a reason.
    func testFlowsPendingWhenTheCaptureEndsAreGivenUpOn() {
        var n = namer()
        let unknown = IPAddress(bytes: [203, 0, 113, 7])
        func packet(_ port: UInt16, to dst: IPAddress, flags: UInt8 = 0x02, seq: UInt32 = 1, _ payload: [UInt8] = []) -> Packet {
            Packet(src: me, dst: dst, srcPort: port, dstPort: 443, proto: .tcp, tcpFlags: flags, tcpSeq: seq, payload: payload[...])
        }
        let hello = SnifferParserTests.clientHello(sni: Array("example.org".utf8))
        let half = hello.count / 2
        answer(dnsReply, &n, at: t0)
        _ = n.observe(packet(1000, to: peer), at: t0)
        _ = n.observe(packet(1001, to: unknown), at: t0)
        _ = n.observe(packet(1001, to: unknown, flags: 0x18, seq: 2, Array(clientHelloRecord.prefix(50))), at: t0)
        _ = n.observe(packet(1002, to: unknown), at: t0)
        _ = n.observe(packet(1002, to: unknown, flags: 0x18, seq: 2, Array("SSH-2.0-OpenSSH\r\n".utf8)), at: t0)
        XCTAssertEqual(n.observe(udp(to: unknown, SnifferParserTests.sealInitial([0x06, 0x00, 0x40 | UInt8(half >> 8), UInt8(half & 0xff)] + hello[..<half])), at: t0),
                       [FlowEvent(key: FlowKey(proto: .udp, localPort: 50000, remote: unknown, remotePort: 443), kind: .opened, start: t0)], "half a ClientHello")

        XCTAssertEqual(n.endCapture().sorted { $0.key.localPort < $1.key.localPort }, [
            FlowEvent(key: FlowKey(proto: .tcp, localPort: 1000, remote: peer, remotePort: 443), kind: .named("cdn.example.net", .dns), start: t0),
            FlowEvent(key: FlowKey(proto: .tcp, localPort: 1001, remote: unknown, remotePort: 443), kind: .unnamed(.captureEnded), start: t0),
            FlowEvent(key: FlowKey(proto: .udp, localPort: 50000, remote: unknown, remotePort: 443), kind: .unnamed(.captureEnded), start: t0),
        ], "the DNS map's name, else a reason; nothing for the finished one")
    }

    func testOneAnswerRepeatedStaysOneEntryAndIsStillForgotten() {
        var n = namer()
        for i in 0..<(3 * FlowNamer.dnsCapacity) { answer(dnsReply, &n, at: t0 + Double(i) / 10_000) }
        XCTAssertEqual(n.dnsCount, 1)
        _ = n.expire(now: t0 + 2 + FlowNamer.dnsRemembered)
        XCTAssertEqual(n.dnsCount, 0)
    }

    func testDNSMapIsOnlyConsultedOnceAndForgotten() {
        var n = namer()
        _ = n.observe(tcp(flags: 0x02, seq: 1), at: t0)
        XCTAssertEqual(n.expire(now: t0 + 4), [], "nothing in the map")
        answer(dnsReply, &n, at: t0 + 5)
        XCTAssertEqual(n.expire(now: t0 + 6), [], "a reply arriving after the fallback ran does not rename")
        _ = n.expire(now: t0 + 5 + FlowNamer.dnsRemembered)
        XCTAssertEqual(n.dnsCount, 0)
    }

    func testIdleFlowsAreForgottenAndOldOnesGivenUpOn() {
        var n = namer()
        _ = n.observe(tcp(flags: 0x02, seq: 1000), at: t0)
        _ = n.expire(now: t0 + FlowNamer.finalizeAfter)
        XCTAssertEqual(n.observe(tcp(flags: 0x18, seq: 1001, clientHelloRecord), at: t0 + FlowNamer.finalizeAfter), [], "given up: the handshake came too late")
        XCTAssertEqual(n.flowCount, 1)
        _ = n.expire(now: t0 + FlowNamer.finalizeAfter + FlowNamer.idleAfter)
        XCTAssertEqual(n.flowCount, 0)
        XCTAssertEqual(n.observe(tcp(flags: 0x02, seq: 1), at: t0 + 200), [FlowEvent(key: tcpKey, kind: .opened, start: t0 + 200)], "the same addresses again are a new connection")
    }

    func testDirectionAndScope() {
        var n = namer()
        XCTAssertEqual(n.observe(tcp(from: peer, to: me, flags: 0x02, seq: 1), at: t0), [], "inbound SYN: not ours")
        XCTAssertEqual(n.observe(tcp(to: IPAddress(bytes: [192, 168, 1, 20]), flags: 0x02, seq: 1), at: t0), [], "this network needs no public name")
        let newAddress = IPAddress(bytes: [10, 0, 0, 9])
        XCTAssertEqual(n.observe(tcp(from: newAddress, flags: 0x02, seq: 1), at: t0), [], "not known as ours yet")
        XCTAssertTrue(n.endpointsUnknown(tcp(from: newAddress, flags: 0x02, seq: 1)), "to the internet from an address not known as ours: the set is stale")
        XCTAssertTrue(n.endpointsUnknown(tcp(from: IPAddress(bytes: [203, 0, 113, 9]), flags: 0x02, seq: 1)))
        XCTAssertFalse(n.endpointsUnknown(tcp(from: me, flags: 0x02, seq: 1)), "ours")
        XCTAssertFalse(n.endpointsUnknown(tcp(from: peer, to: me, flags: 0x12, seq: 1)), "inbound to us")
        XCTAssertFalse(n.endpointsUnknown(tcp(from: newAddress, to: IPAddress(bytes: [192, 168, 1, 20]), flags: 0x02, seq: 1)), "this network: no public destination to judge by")
        XCTAssertFalse(n.endpointsUnknown(dnsReply))
        n.updateLocalAddresses([newAddress])
        XCTAssertEqual(n.observe(tcp(from: newAddress, flags: 0x02, seq: 1), at: t0).count, 1)
        n.updateLocalAddresses([])
        XCTAssertEqual(n.observe(tcp(from: newAddress, flags: 0x02, seq: 2), at: t0 + 200).count, 1, "an empty reading keeps the old set")
    }

    /// A check of the interface that lacks an address drops it only at the second in a row
    /// that also shows another address in its place.
    func testAnAddressIsDroppedAfterTwoChecksThatShowAnotherInItsPlace() {
        let moved = IPAddress(bytes: [10, 0, 0, 9])
        func isOurs(_ address: IPAddress, to n: FlowNamer) -> Bool { !n.endpointsUnknown(tcp(from: address, flags: 0x02, seq: 1)) }
        var n = namer()
        n.followLocalAddresses([moved], at: 1)
        XCTAssertTrue(isOurs(me, to: n), "one check without it is not enough")
        XCTAssertTrue(isOurs(moved, to: n), "the address gained is ours at once")
        n.followLocalAddresses([me, moved], at: 2)
        n.followLocalAddresses([moved], at: 3)
        XCTAssertTrue(isOurs(me, to: n), "nor are two with a check between them that had it")
        n.followLocalAddresses([], at: 4)
        n.followLocalAddresses([moved], at: 5)
        XCTAssertTrue(isOurs(me, to: n), "or with one between them that showed nothing in its place")
        n.followLocalAddresses([moved], at: 6)
        XCTAssertFalse(isOurs(me, to: n), "two in a row are")
        XCTAssertTrue(isOurs(moved, to: n))
    }

    /// An address the interface has lost with no routable one in its place, as when a lease
    /// runs out and it gives itself a link-local one, is dropped once no check has found it
    /// for a minute: the network can give it to another host, whose connection to this Mac
    /// then came in. A check that finds it again starts the minute over, and one that finds
    /// the interface with no address at all drops nothing.
    func testAnAddressNoCheckHasFoundForAMinuteIsDropped() {
        let selfAssigned = IPAddress(bytes: [169, 254, 20, 7])
        let global = IPAddress(bytes: [0x20, 0x01, 0x0d, 0xb8, 0, 1] + [UInt8](repeating: 0, count: 9) + [0x10])
        let linkLocal = IPAddress(bytes: [0xfe, 0x80] + [UInt8](repeating: 0, count: 13) + [1])
        let accepted = FlowEvent(key: FlowKey(proto: .tcp, localPort: 50000, remote: me, remotePort: 51000), kind: .accepted, start: t0)
        let lost: Set<IPAddress> = [selfAssigned, linkLocal]

        var n = FlowNamer(localAddresses: [me, global, linkLocal], resolvers: [resolver])
        n.followLocalAddresses([me, global, linkLocal], at: 100)
        for second in stride(from: 101.0, through: 159, by: 1) { n.followLocalAddresses(lost, at: second) }
        XCTAssertEqual(n.localAddresses, [me, global, linkLocal, selfAssigned], "kept while the checks have lacked them for under a minute")
        XCTAssertEqual(n.observe(tcp(from: selfAssigned, to: me, port: 51000, flags: 0x12, seq: 1), at: t0), [], "a packet to an address still held is to this Mac")
        n.followLocalAddresses(lost, at: 160)
        XCTAssertEqual(n.localAddresses, lost, "dropped once no check has found them for a minute, in both families")
        XCTAssertEqual(n.observe(tcp(from: selfAssigned, to: me, port: 51000, flags: 0x12, seq: 1), at: t0), [accepted], "the host that has the address now connected in")
        n.followLocalAddresses([me, selfAssigned, linkLocal], at: 161)
        XCTAssertTrue(n.localAddresses.contains(me), "an address the interface has again is this Mac's again")

        var back = namer()
        back.followLocalAddresses([me], at: 100)
        for second in stride(from: 101.0, through: 130, by: 1) { back.followLocalAddresses([selfAssigned], at: second) }
        back.followLocalAddresses([me, selfAssigned], at: 131)
        for second in stride(from: 132.0, through: 190, by: 1) { back.followLocalAddresses([selfAssigned], at: second) }
        XCTAssertTrue(back.localAddresses.contains(me), "a check that found it started the minute over")
        back.followLocalAddresses([selfAssigned], at: 191)
        XCTAssertFalse(back.localAddresses.contains(me))

        var bare = namer()
        bare.followLocalAddresses([me], at: 100)
        for second in stride(from: 101.0, through: 400, by: 1) { bare.followLocalAddresses([], at: second) }
        XCTAssertEqual(bare.localAddresses, [me], "an interface with no address keeps the ones it had")
        bare.followLocalAddresses([selfAssigned], at: 401)
        XCTAssertEqual(bare.localAddresses, [selfAssigned], "until a check finds it with one")

        var read = namer()
        read.followLocalAddresses([me], at: 100)
        for second in stride(from: 101.0, through: 150, by: 1) { read.followLocalAddresses([selfAssigned], at: second) }
        read.updateLocalAddresses([me, selfAssigned])
        for second in stride(from: 151.0, through: 170, by: 1) { read.followLocalAddresses([selfAssigned], at: second) }
        XCTAssertTrue(read.localAddresses.contains(me), "a reading prompted by a packet that found it started the minute over too")
    }

    func testFlowKeyTextMatchesConnectionShape() {
        XCTAssertEqual(tcpKey.text, "tcp/50000>17.253.144.10:443")
        XCTAssertEqual(FlowKey(proto: .udp, localPort: 1, remote: IPAddress(bytes: [0x26, 0x06, 0x47, 0] + [UInt8](repeating: 0, count: 10) + [0x11, 0x11]), remotePort: 443).text,
                       "udp/1>2606:4700::1111:443")
    }
}
