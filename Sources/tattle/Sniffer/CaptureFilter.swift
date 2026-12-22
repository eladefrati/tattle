import Foundation

/// A kernel packet filter (classic BPF, net/bpf.h) that keeps only what the parsers
/// read, so a download is dropped in the kernel instead of copied into the app:
///
/// - outbound TCP SYNs, this Mac's answers to a peer's among them (a SYN-ACK), and outbound
///   TCP segments carrying payload (the ClientHello, the HTTP request line);
/// - outbound UDP datagrams that can be a QUIC client Initial: at least 1200 bytes of
///   payload, first byte a long header with the fixed bit;
/// - outbound UDP to port 53 that starts as a standard DNS query with one question (this
///   Mac's DNS queries, as `DNS.parseQuery` reads them) and inbound UDP from port 53 (the
///   replies, which are taken only when they answer one of those queries); of both, where
///   the program is given this Mac's resolvers, only those to and from one of them.
///
/// Outbound is told from the interface's own hardware address on Ethernet, and from the
/// interface's addresses on links without one. A frame from that hardware address which is
/// addressed to it, or to a broadcast or multicast address, is dropped: another host can
/// send one, and this Mac sends the parsers nothing so addressed, except on a network whose
/// gateway answers at such an address, where those frames are kept (ADR-0006). Fragments
/// other than the first are dropped; IPv6 extension headers are not followed (a host's own
/// TCP and UDP rarely have any).
struct CaptureFilter: Equatable, Sendable {
    struct Instruction: Equatable, Sendable {
        var code: UInt16
        var jt: UInt8
        var jf: UInt8
        var k: UInt32
    }

    /// How a packet is known to leave this Mac.
    enum Direction: Equatable, Sendable {
        /// Its Ethernet source is this hardware address, and its destination another host's:
        /// not this address, nor a broadcast or multicast one unless the interface's gateway
        /// answers at one, where everything sent past the link is addressed so (ADR-0006).
        case hardwareAddress([UInt8], gatewayAtGroupAddress: Bool = false)
        /// Its IP source is one of these addresses (4 or 16 bytes each).
        case sourceAddresses([[UInt8]])

        var hardwareAddress: [UInt8]? {
            if case .hardwareAddress(let address, _) = self { return address }
            return nil
        }

        var gatewayAtGroupAddress: Bool {
            if case .hardwareAddress(_, true) = self { return true }
            return false
        }
    }

    static let snapLength: UInt32 = 2048
    /// The longest program the kernel takes, in instructions (BPF_MAXINSNS, net/bpf.h).
    static let maximumLength = 512

    /// The length of a link type's header, or nil for a type this filter has no layout for.
    static func linkHeaderLength(_ linkType: UInt32) -> UInt32? {
        switch linkType {
        case PacketCapture.linkEthernet: 14
        case PacketCapture.linkNull: 4
        case PacketCapture.linkRaw: 0
        default: nil
        }
    }

    var instructions: [Instruction]

    /// The program that copies every packet, up to the snap length: what the kernel is given
    /// where `program` builds none.
    static let copyingEverything = CaptureFilter(instructions: [Instruction(code: Op.ret | Op.k, jt: 0, jf: 0, k: snapLength)])

    /// The program for a link type, or nil for one this filter has no layout for, or when
    /// so many addresses make it longer than the kernel takes. `resolvers` (4 or 16 bytes
    /// each) are the servers whose port-53 traffic is kept; with none, any server's is.
    static func program(linkType: UInt32, direction: Direction, resolvers: [[UInt8]] = []) -> CaptureFilter? {
        guard let linkLength = linkHeaderLength(linkType) else { return nil }
        if case .hardwareAddress(let mac, _) = direction, mac.count != 6 || linkType != PacketCapture.linkEthernet { return nil }

        var a = Assembler()
        let v4 = a.label(), v6 = a.label(), accept = a.label(), drop = a.label()
        let L = linkLength

        // IP version from the first nibble after the link header.
        a.loadByte(at: L)
        a.and(0xf0)
        a.jumpIfEqual(0x40, v4, else: nil)
        a.jumpIfEqual(0x60, v6, else: drop)

        a.mark(v4)
        let v4out = a.label(), v4in = a.label()
        a.loadHalf(at: L + 6)
        a.jumpIfSet(0x1fff, drop, else: nil)  // not the first fragment
        emitDirection(&a, direction, linkLength: L, family: .v4, outbound: v4out, inbound: v4in, drop: drop)
        a.mark(v4out)
        let v4tcp = a.label(), v4udp = a.label()
        a.loadByte(at: L + 9)
        a.jumpIfEqual(6, v4tcp, else: nil)
        a.jumpIfEqual(17, v4udp, else: drop)
        a.mark(v4tcp)
        a.loadXHeaderLength(at: L)
        a.loadByteIndexed(at: L + 13)  // TCP flags
        a.jumpIfSet(0x02, accept, else: nil)
        a.loadHalf(at: L + 2)  // total length
        a.subtractX()
        a.store(0)
        a.loadByteIndexed(at: L + 12)  // data offset
        emitPayloadCheck(&a, accept: accept, drop: drop)
        a.mark(v4udp)
        let v4query = a.label()
        a.loadXHeaderLength(at: L)
        a.loadHalfIndexed(at: L + 2)  // UDP destination port
        a.jumpIfEqual(53, v4query, else: nil)
        a.loadHalfIndexed(at: L + 4)  // UDP length
        emitInitialCheck(&a, firstByte: { $0.loadByteIndexed(at: L + 8) }, accept: accept, drop: drop)
        a.mark(v4query)
        if !resolvers.isEmpty {
            let toResolver = a.label()
            emitAddressMatch(&a, resolvers, family: .v4, at: L + 16, hit: toResolver, miss: drop)
            a.mark(toResolver)
        }
        emitQueryCheck(&a, flags: { $0.loadByteIndexed(at: L + 8 + 2) }, questions: { $0.loadHalfIndexed(at: L + 8 + 4) }, accept: accept, drop: drop)
        a.mark(v4in)
        a.loadByte(at: L + 9)
        a.jumpIfEqual(17, nil, else: drop)
        a.loadXHeaderLength(at: L)
        a.loadHalfIndexed(at: L)  // UDP source port
        if resolvers.isEmpty {
            a.jumpIfEqual(53, accept, else: drop)
        } else {
            a.jumpIfEqual(53, nil, else: drop)
            emitAddressMatch(&a, resolvers, family: .v4, at: L + 12, hit: accept, miss: drop)
        }

        a.mark(v6)
        let v6out = a.label(), v6in = a.label()
        emitDirection(&a, direction, linkLength: L, family: .v6, outbound: v6out, inbound: v6in, drop: drop)
        a.mark(v6out)
        let v6tcp = a.label(), v6udp = a.label()
        a.loadByte(at: L + 6)
        a.jumpIfEqual(6, v6tcp, else: nil)
        a.jumpIfEqual(17, v6udp, else: drop)
        a.mark(v6tcp)
        a.loadByte(at: L + 40 + 13)
        a.jumpIfSet(0x02, accept, else: nil)
        a.loadHalf(at: L + 4)  // payload length
        a.store(0)
        a.loadByte(at: L + 40 + 12)
        emitPayloadCheck(&a, accept: accept, drop: drop)
        a.mark(v6udp)
        let v6query = a.label()
        a.loadHalf(at: L + 40 + 2)
        a.jumpIfEqual(53, v6query, else: nil)
        a.loadHalf(at: L + 40 + 4)
        emitInitialCheck(&a, firstByte: { $0.loadByte(at: L + 40 + 8) }, accept: accept, drop: drop)
        a.mark(v6query)
        if !resolvers.isEmpty {
            let toResolver = a.label()
            emitAddressMatch(&a, resolvers, family: .v6, at: L + 24, hit: toResolver, miss: drop)
            a.mark(toResolver)
        }
        emitQueryCheck(&a, flags: { $0.loadByte(at: L + 40 + 8 + 2) }, questions: { $0.loadHalf(at: L + 40 + 8 + 4) }, accept: accept, drop: drop)
        a.mark(v6in)
        a.loadByte(at: L + 6)
        a.jumpIfEqual(17, nil, else: drop)
        a.loadHalf(at: L + 40)
        if resolvers.isEmpty {
            a.jumpIfEqual(53, accept, else: drop)
        } else {
            a.jumpIfEqual(53, nil, else: drop)
            emitAddressMatch(&a, resolvers, family: .v6, at: L + 8, hit: accept, miss: drop)
        }

        a.mark(accept)
        a.ret(snapLength)
        a.mark(drop)
        a.ret(0)
        guard let instructions = a.resolve(), instructions.count <= maximumLength else { return nil }
        return CaptureFilter(instructions: instructions)
    }

    private enum Family { case v4, v6 }

    private static func emitDirection(_ a: inout Assembler, _ direction: Direction, linkLength L: UInt32, family: Family, outbound: Assembler.Label, inbound: Assembler.Label, drop: Assembler.Label) {
        switch direction {
        case .hardwareAddress(let mac, let gatewayAtGroupAddress):
            let high = UInt32(mac[0]) << 24 | UInt32(mac[1]) << 16 | UInt32(mac[2]) << 8 | UInt32(mac[3])
            let low = UInt32(mac[4]) << 8 | UInt32(mac[5])
            a.loadWord(at: 6)
            a.jumpIfEqual(high, nil, else: inbound)
            a.loadHalf(at: 10)
            a.jumpIfEqual(low, nil, else: inbound)
            // From the interface's address, and outbound only if addressed to another host's:
            // not to a group address (the first byte's low bit), unless the gateway answers
            // at one, nor to the interface's own.
            if !gatewayAtGroupAddress {
                a.loadByte(at: 0)
                a.jumpIfSet(0x01, drop, else: nil)
            }
            a.loadWord(at: 0)
            a.jumpIfEqual(high, nil, else: outbound)
            a.loadHalf(at: 4)
            a.jumpIfEqual(low, drop, else: outbound)
        case .sourceAddresses(let addresses):
            emitAddressMatch(&a, addresses, family: family, at: family == .v4 ? L + 12 : L + 8, hit: outbound, miss: inbound)
        }
    }

    /// Goes to `hit` when the address at `offset` is one of those of `addresses` that are of
    /// the family, and to `miss` when it is none of them.
    private static func emitAddressMatch(_ a: inout Assembler, _ addresses: [[UInt8]], family: Family, at offset: UInt32, hit: Assembler.Label, miss: Assembler.Label) {
        let wanted = family == .v4 ? 4 : 16
        for address in addresses where address.count == wanted {
            let next = a.label()
            for word in 0..<(wanted / 4) {
                let value = UInt32(address[word * 4]) << 24 | UInt32(address[word * 4 + 1]) << 16
                    | UInt32(address[word * 4 + 2]) << 8 | UInt32(address[word * 4 + 3])
                a.loadWord(at: offset + UInt32(word * 4))
                let last = word == wanted / 4 - 1
                a.jumpIfEqual(value, last ? hit : nil, else: next)
            }
            a.mark(next)
        }
        a.jump(miss)
    }

    /// A holds the UDP length; accepts a datagram that can be a QUIC client Initial.
    private static func emitInitialCheck(_ a: inout Assembler, firstByte load: (inout Assembler) -> Void, accept: Assembler.Label, drop: Assembler.Label) {
        a.jumpIfGreater(UInt32(8 + QUIC.minimumInitialDatagram - 1), nil, else: drop)
        load(&a)
        a.and(0xc0)
        a.jumpIfEqual(0xc0, accept, else: drop)
    }

    /// Accepts a datagram that starts as a standard DNS query with one question, the test
    /// `DNS.parseQuery` makes before it reads a name: `flags` loads the first byte of the
    /// message's flags (the reply bit and the operation), `questions` its question count.
    /// One too short to hold them loads nothing and is dropped.
    private static func emitQueryCheck(_ a: inout Assembler, flags: (inout Assembler) -> Void, questions: (inout Assembler) -> Void, accept: Assembler.Label, drop: Assembler.Label) {
        flags(&a)
        a.jumpIfSet(0xf8, drop, else: nil)
        questions(&a)
        a.jumpIfEqual(1, accept, else: drop)
    }

    /// A holds the transport header's data-offset byte and M[0] the bytes from the
    /// transport header on; accepts when payload follows the header.
    private static func emitPayloadCheck(_ a: inout Assembler, accept: Assembler.Label, drop: Assembler.Label) {
        a.shiftRight(4)
        a.shiftLeft(2)
        a.toX()
        a.loadMemory(0)
        a.subtractX()
        a.jumpIfGreater(0, accept, else: drop)
    }

    /// The checks the kernel makes before accepting a program (bpf_validate): it is no
    /// longer than the kernel takes, jumps go forward and land inside the program, memory
    /// slots exist, it ends in a return.
    var isValid: Bool {
        let count = instructions.count
        guard count > 0, count <= Self.maximumLength else { return false }
        for (index, insn) in instructions.enumerated() {
            switch insn.code & 0x07 {
            case Op.jmp:
                if insn.code & 0xf0 == Op.ja {
                    guard index + 1 + Int(insn.k) < count else { return false }
                } else {
                    guard index + 1 + Int(insn.jt) < count, index + 1 + Int(insn.jf) < count else { return false }
                }
            case Op.st, Op.stx:
                guard insn.k < 16 else { return false }
            case Op.ld, Op.ldx:
                if insn.code & 0xe0 == Op.mem { guard insn.k < 16 else { return false } }
            default:
                break
            }
        }
        return instructions[count - 1].code & 0x07 == Op.ret
    }

    private enum Op {
        static let ld: UInt16 = 0x00, ldx: UInt16 = 0x01, st: UInt16 = 0x02, stx: UInt16 = 0x03
        static let alu: UInt16 = 0x04, jmp: UInt16 = 0x05, ret: UInt16 = 0x06, misc: UInt16 = 0x07
        static let w: UInt16 = 0x00, h: UInt16 = 0x08, b: UInt16 = 0x10
        static let imm: UInt16 = 0x00, abs: UInt16 = 0x20, ind: UInt16 = 0x40, mem: UInt16 = 0x60, msh: UInt16 = 0xa0
        static let sub: UInt16 = 0x10, and: UInt16 = 0x50, lsh: UInt16 = 0x60, rsh: UInt16 = 0x70
        static let ja: UInt16 = 0x00, jeq: UInt16 = 0x10, jgt: UInt16 = 0x20, jset: UInt16 = 0x40
        static let k: UInt16 = 0x00, x: UInt16 = 0x08
        static let tax: UInt16 = 0x00
    }

    /// Emits instructions with symbolic jump targets and resolves them to the relative
    /// offsets BPF wants, which must be forward and, for a conditional jump, at most 255: a
    /// branch whose target is farther goes there by way of an unconditional jump, which
    /// reaches any distance. A missing target falls through.
    private struct Assembler {
        struct Label: Hashable { let id: Int }

        private enum Target {
            case label(Label)
            case none
        }

        private struct Pending {
            var code: UInt16
            var k: UInt32
            var jt: Target
            var jf: Target
            var ja: Target
        }

        private var pending: [Pending] = []
        private var positions: [Label: Int] = [:]
        private var nextID = 0

        mutating func label() -> Label {
            defer { nextID += 1 }
            return Label(id: nextID)
        }

        mutating func mark(_ label: Label) { positions[label] = pending.count }

        private mutating func emit(_ code: UInt16, _ k: UInt32 = 0, jt: Label? = nil, jf: Label? = nil, ja: Label? = nil) {
            pending.append(Pending(code: code, k: k, jt: jt.map(Target.label) ?? .none,
                                   jf: jf.map(Target.label) ?? .none, ja: ja.map(Target.label) ?? .none))
        }

        mutating func loadByte(at offset: UInt32) { emit(Op.ld | Op.b | Op.abs, offset) }
        mutating func loadHalf(at offset: UInt32) { emit(Op.ld | Op.h | Op.abs, offset) }
        mutating func loadWord(at offset: UInt32) { emit(Op.ld | Op.w | Op.abs, offset) }
        mutating func loadByteIndexed(at offset: UInt32) { emit(Op.ld | Op.b | Op.ind, offset) }
        mutating func loadHalfIndexed(at offset: UInt32) { emit(Op.ld | Op.h | Op.ind, offset) }
        /// X = 4 * (P[offset] & 0xf): the IPv4 header length.
        mutating func loadXHeaderLength(at offset: UInt32) { emit(Op.ldx | Op.b | Op.msh, offset) }
        mutating func loadMemory(_ slot: UInt32) { emit(Op.ld | Op.w | Op.mem, slot) }
        mutating func store(_ slot: UInt32) { emit(Op.st, slot) }
        mutating func and(_ value: UInt32) { emit(Op.alu | Op.and | Op.k, value) }
        mutating func subtractX() { emit(Op.alu | Op.sub | Op.x) }
        mutating func shiftRight(_ bits: UInt32) { emit(Op.alu | Op.rsh | Op.k, bits) }
        mutating func shiftLeft(_ bits: UInt32) { emit(Op.alu | Op.lsh | Op.k, bits) }
        mutating func toX() { emit(Op.misc | Op.tax) }
        // A nil branch falls through to the next instruction.
        mutating func jumpIfEqual(_ value: UInt32, _ jt: Label?, else jf: Label?) { emit(Op.jmp | Op.jeq | Op.k, value, jt: jt, jf: jf) }
        mutating func jumpIfGreater(_ value: UInt32, _ jt: Label?, else jf: Label?) { emit(Op.jmp | Op.jgt | Op.k, value, jt: jt, jf: jf) }
        mutating func jumpIfSet(_ mask: UInt32, _ jt: Label?, else jf: Label?) { emit(Op.jmp | Op.jset | Op.k, mask, jt: jt, jf: jf) }
        mutating func jump(_ target: Label) { emit(Op.jmp | Op.ja, ja: target) }
        mutating func ret(_ length: UInt32) { emit(Op.ret | Op.k, length) }

        /// Nil when a jump goes backward. A branch of a conditional jump whose target is
        /// more than 255 instructions ahead is given an unconditional jump to it, placed
        /// right after the conditional one: the true branch's first, then the false one's.
        /// Each one added moves what follows it and can put another target out of reach, so
        /// the branches that need one are found over again until none is added.
        func resolve() -> [Instruction]? {
            var far = [(jt: Bool, jf: Bool)](repeating: (false, false), count: pending.count)
            while true {
                // Where each pending instruction lands, and after the last, the program's end.
                var starts: [Int] = []
                var next = 0
                for flags in far {
                    starts.append(next)
                    next += 1 + (flags.jt ? 1 : 0) + (flags.jf ? 1 : 0)
                }
                starts.append(next)

                var instructions: [Instruction] = []
                var added = false
                for (index, p) in pending.enumerated() {
                    let at = starts[index]
                    /// Where a branch goes: its label, or with none the instruction after
                    /// this one and its long jumps.
                    func destination(_ target: Target) -> Int {
                        guard case .label(let label) = target, let position = positions[label] else { return starts[index + 1] }
                        return starts[position]
                    }
                    if case .label = p.ja {
                        let k = destination(p.ja) - (at + 1)
                        guard k >= 0 else { return nil }
                        instructions.append(Instruction(code: p.code, jt: 0, jf: 0, k: UInt32(k)))
                        continue
                    }
                    let jt = destination(p.jt) - (at + 1), jf = destination(p.jf) - (at + 1)
                    guard jt >= 0, jf >= 0 else { return nil }
                    if !far[index].jt, jt > 255 {
                        far[index].jt = true
                        added = true
                    }
                    if !far[index].jf, jf > 255 {
                        far[index].jf = true
                        added = true
                    }
                    guard !added else { continue }
                    // The true branch's long jump is the next instruction; the false
                    // branch's follows it, when there are both.
                    instructions.append(Instruction(code: p.code, jt: far[index].jt ? 0 : UInt8(jt),
                                                    jf: far[index].jf ? (far[index].jt ? 1 : 0) : UInt8(jf), k: p.k))
                    if far[index].jt { instructions.append(Instruction(code: Op.jmp | Op.ja, jt: 0, jf: 0, k: UInt32(jt - 1))) }
                    if far[index].jf { instructions.append(Instruction(code: Op.jmp | Op.ja, jt: 0, jf: 0, k: UInt32(jf - (far[index].jt ? 2 : 1)))) }
                }
                if !added { return instructions }
            }
        }
    }
}
