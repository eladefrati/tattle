import Foundation
import os

/// Reads packets from the default route's interface on its own thread and reports flow
/// events. Follows the interface when the default route moves; retries when the device
/// cannot be opened, which is the state while the broker (ADR-0003) is not installed, after
/// a wait that ends early if the route changes; and when a read fails: at once if the route
/// has left the interface, and otherwise after a wait that grows while reads keep failing,
/// and that ends early if the route changes meanwhile.
final class Sniffer: @unchecked Sendable {
    enum Status: Equatable, Sendable {
        case stopped
        case capturing(interface: String)
        case unavailable(CaptureError)
    }

    /// How the capture is obtained for an interface: the broker's descriptor when the
    /// broker is installed, else the device directly.
    typealias Opener = @Sendable (String) throws -> any CaptureSource

    /// What the loop reads about the machine's interfaces; tests change it underneath.
    struct Host: Sendable {
        var primaryInterface: @Sendable () -> String? = { PacketCapture.primaryInterface() }
        var hardwareAddress: @Sendable (String) -> [UInt8]? = { PacketCapture.hardwareAddress(of: $0) }
        /// The hardware addresses one interface's gateways answer at, those that can be read.
        var gatewayHardwareAddresses: @Sendable (String) -> [[UInt8]] = { PacketCapture.gatewayHardwareAddresses(of: $0) }
        /// One interface's addresses.
        var addresses: @Sendable (String) -> Set<IPAddress> = { localAddresses(of: $0) }
        var resolvers: @Sendable () -> Set<IPAddress> = { systemResolvers() }
        /// How often the default route, the gateway's hardware address and the resolvers are
        /// read under an open capture, and the route during a wait to open one.
        var interfaceCheckEvery: TimeInterval = 5
        /// How often the interface's hardware address and its addresses are read under an
        /// open capture. When they change the kernel filter drops what this Mac sends until
        /// it is rebuilt, and nothing dropped there can prompt a reading.
        var addressCheckEvery: TimeInterval = 1
        /// The wait before reopening after the first failed read, where the route is still
        /// on the interface; it doubles at each one that follows, up to `retryAfter`.
        var readRetryAfter: TimeInterval = 1
    }

    private let open: Opener
    private let host: Host
    /// The interfaces whose gateway was found at a group hardware address, each logged once.
    private let groupGatewaysLogged = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    private let onEvents: @Sendable ([FlowEvent]) -> Void
    private let onStatus: @Sendable (Status) -> Void

    /// A run's stop flag, which the run's waits sleep on: a stop ends one at once, and until
    /// then a wait wakes for nothing.
    private final class Stop: @unchecked Sendable {
        private let condition = NSCondition()
        private var requested = false

        var isRequested: Bool {
            condition.lock()
            defer { condition.unlock() }
            return requested
        }

        func request() {
            condition.lock()
            requested = true
            condition.broadcast()
            condition.unlock()
        }

        /// Sleeps until `deadline`, or until a stop; returns at once after one.
        func wait(until deadline: Date) {
            condition.lock()
            while !requested, condition.wait(until: deadline) {}
            condition.unlock()
        }
    }

    /// The current run's stop flag and the signal that it has ended. Each run has its own,
    /// so a start right after a stop cannot clear the flag the old run is still to read.
    private var current: (stop: Stop, ended: DispatchSemaphore)?
    /// The stopped run the next one must wait for: runs form a chain, so two never overlap and
    /// a stopped run's last report always precedes the next run's first.
    private var predecessor: DispatchSemaphore?

    private static let retryAfter: TimeInterval = 30
    /// How often a packet from an unknown address, IP or hardware, may trigger a refresh.
    private static let staleRefreshEvery: TimeInterval = 1
    private static let readTimeout: Duration = .milliseconds(500)
    /// How often the time-driven work runs. In immediate mode every burst ends a read, so
    /// running it per read cost a pass over every flow per burst; its deadlines are seconds
    /// apart, and a second late changes nothing.
    private static let expireEvery: TimeInterval = 1
    /// Longest a run can be unreachable by its stop flag: a broker request, or one read. A
    /// predecessor still going after this and a margin is wedged, and is left to end on its
    /// own, under its own stop flag.
    private static let predecessorWait = CaptureBroker.requestTimeout + 3

    init(open: @escaping Opener = { try PacketCapture.obtain(interface: $0, timeout: Sniffer.readTimeout) },
         host: Host = Host(),
         onEvents: @escaping @Sendable ([FlowEvent]) -> Void,
         onStatus: @escaping @Sendable (Status) -> Void) {
        self.open = open
        self.host = host
        self.onEvents = onEvents
        self.onStatus = onStatus
    }

    func start() {
        guard current == nil else { return }
        let stop = Stop()
        let ended = DispatchSemaphore(value: 0)
        current = (stop, ended)
        let previous = predecessor
        predecessor = nil
        let thread = Thread { [self] in
            if let previous, previous.wait(timeout: .now() + Self.predecessorWait) == .timedOut {
                Log.sniffer.error("the previous capture run did not end within \(Self.predecessorWait) s")
            }
            run(stop)
            ended.signal()
        }
        thread.name = "tattle.sniffer"
        thread.qualityOfService = .utility
        thread.start()
    }

    /// Asks the run to end and returns at once, so the caller (the main actor, after an
    /// install) never waits on a broker request. The next `start` begins only after this run
    /// has closed its capture device and reported `.stopped`.
    func stop() {
        guard let run = current else { return }
        current = nil
        predecessor = run.ended
        run.stop.request()
    }

    /// Why a capture's reading ended.
    private enum CaptureEnd {
        case stopped
        /// The default route moved to another interface.
        case moved
        case readFailed(CaptureError)
    }

    private func run(_ stop: Stop) {
        var lastFailure: CaptureError?
        /// Captures in a row that ended in a failed read.
        var readFailures = 0
        while !stop.isRequested {
            guard let interface = host.primaryInterface() else {
                report(.unavailable(.noInterface), previous: &lastFailure)
                waitToOpen(after: nil, stop: stop)
                continue
            }
            let capture: any CaptureSource
            do {
                capture = try open(interface)
            } catch let error as CaptureError {
                guard !stop.isRequested else { break }
                report(.unavailable(error), previous: &lastFailure)
                waitToOpen(after: interface, stop: stop)
                continue
            } catch {
                guard !stop.isRequested else { break }
                report(.unavailable(.open(errno: EIO)), previous: &lastFailure)
                waitToOpen(after: interface, stop: stop)
                continue
            }
            // Stopped while the broker was answering: the descriptor is dropped unused.
            guard !stop.isRequested else { break }
            lastFailure = nil
            let addresses = host.addresses(interface)
            let direction = direction(for: capture, interface: interface, addresses: addresses, gatewayAtGroupAddress: gatewayAtGroupAddress(capture, interface: interface))
            var kernel = KernelFilter()
            installFilter(on: capture, direction: direction, interface: interface, kernel: &kernel)
            onStatus(.capturing(interface: interface))
            // Notice, not info: the unified log keeps notices, so a later comparison can
            // tell when capture was on.
            Log.sniffer.notice("capturing on \(interface, privacy: .public), link type \(capture.dataLinkType), \(capture.isFromBroker ? "through the broker" : "from the device", privacy: .public)")
            let opened = Date()
            switch captureLoop(capture, interface: interface, addresses: addresses, direction: direction, kernel: kernel, shouldStop: { stop.isRequested }) {
            case .stopped:
                break
            case .moved:
                readFailures = 0
            case .readFailed(let error):
                // A device that opens and then fails its reads would otherwise be reopened
                // as fast as the broker answers. One that read for a while first is a new
                // trouble, and starts the waits over.
                if Date().timeIntervalSince(opened) >= Self.retryAfter { readFailures = 0 }
                readFailures += 1
                guard !stop.isRequested else { break }
                // An interface that goes away fails its read, and the route is by then on
                // another, which is opened at once, as when the route moves under a capture
                // that still reads. Only after the first failure in a row: two interfaces
                // failing by turns wait like one.
                let current = host.primaryInterface()
                if readFailures == 1, let current, current != interface {
                    Log.sniffer.notice("the default route moved to \(current, privacy: .public); reopening without a wait")
                    continue
                }
                let delay = min(Self.retryAfter, host.readRetryAfter * pow(2, Double(readFailures - 1)))
                if current == nil {
                    // With no route at all there is nothing to open: that is why the read
                    // failed and what to say, and the wait gives a route time to come back.
                    report(.unavailable(.noInterface), previous: &lastFailure)
                    Log.sniffer.notice("no default route after a failed read; looking again in \(delay, format: .fixed(precision: 1)) s")
                } else {
                    report(.unavailable(error), previous: &lastFailure)
                    Log.sniffer.notice("reopening the capture in \(delay, format: .fixed(precision: 1)) s, after \(readFailures) in a row ended in a failed read")
                }
                // The wait ends early when the route is no longer where this failure found
                // it: one that came back, moved or went is something else to open or to say.
                // A route that had moved before the wait began does not end it.
                waitToOpen(after: current, for: delay, stop: stop)
            }
        }
        onStatus(.stopped)
    }

    /// Reports a failure once, not every retry.
    private func report(_ status: Status, previous: inout CaptureError?) {
        guard case .unavailable(let error) = status else { return }
        if error != previous {
            Log.sniffer.notice("packet capture unavailable: \(error.text, privacy: .public)")
            onStatus(status)
        }
        previous = error
    }

    /// Whether a gateway of the interface answers at a broadcast or multicast hardware address,
    /// so that what this Mac sends past the link is addressed to one (ADR-0006). Read from the
    /// system's neighbour table when a capture opens and at each check of the interface, never
    /// for a packet or at a check of its addresses alone. False while no gateway's address can be read, and on a link whose frames
    /// carry no hardware address.
    private func gatewayAtGroupAddress(_ capture: any CaptureSource, interface: String) -> Bool {
        guard capture.dataLinkType == PacketCapture.linkEthernet else { return false }
        let atGroup = host.gatewayHardwareAddresses(interface).contains { ($0.first ?? 0) & 0x01 != 0 }
        if atGroup, groupGatewaysLogged.withLock({ $0.insert(interface).inserted }) {
            Log.sniffer.notice("the gateway on \(interface, privacy: .public) answers at a broadcast or multicast hardware address; frames to such addresses are read as sent there")
        }
        return atGroup
    }

    /// How the kernel filter tells this interface's outbound packets: by the interface's
    /// hardware address as it is now, or on a link without one by `addresses`, the ones the
    /// namer holds as this Mac's.
    private func direction(for capture: any CaptureSource, interface: String, addresses: Set<IPAddress>, gatewayAtGroupAddress: Bool) -> CaptureFilter.Direction {
        if capture.dataLinkType == PacketCapture.linkEthernet, let mac = host.hardwareAddress(interface) {
            return .hardwareAddress(mac, gatewayAtGroupAddress: gatewayAtGroupAddress)
        }
        // Only this interface's: every address costs instructions, and a packet captured
        // here leaves from one of them. Sorted, so an unchanged set compares equal.
        return .sourceAddresses(addresses.map(\.bytes).sorted { $0.lexicographicallyPrecedes($1) })
    }

    /// One capture's kernel filter, as far as this side knows it.
    private struct KernelFilter {
        /// What the filter the kernel holds was built for. Nil while it holds none, or still
        /// holds the one from before an install it refused: the install is then tried again.
        var direction: CaptureFilter.Direction?
        /// The kernel has taken a filter on this capture, and keeps it when it refuses the next.
        var holdsOne = false
        /// The last install was refused; said once, not at every try.
        var refused = false
    }

    /// Gives the kernel the filter for a direction. Where no program can be built for it, the
    /// one given copies every packet, so that a filter built for other addresses does not stay.
    /// A program the kernel refuses leaves `kernel.direction` nil, which has the next check of
    /// the interface try again.
    private func installFilter(on capture: any CaptureSource, direction: CaptureFilter.Direction, interface: String, kernel: inout KernelFilter) {
        let filter: CaptureFilter
        if let program = CaptureFilter.program(linkType: capture.dataLinkType, direction: direction) {
            filter = program
        } else {
            filter = .copyingEverything
            if !kernel.refused {
                let why = CaptureFilter.linkHeaderLength(capture.dataLinkType) == nil
                    ? "link type \(capture.dataLinkType) has no layout" : "its addresses are too many for one program"
                Log.sniffer.notice("no kernel filter on \(interface, privacy: .public), \(why, privacy: .public); copying every packet")
            }
        }
        do {
            try capture.install(filter)
            if kernel.refused { Log.sniffer.notice("the kernel took the filter on \(interface, privacy: .public) that it refused before") }
            kernel = KernelFilter(direction: direction, holdsOne: true, refused: false)
        } catch {
            if !kernel.refused {
                let left = kernel.holdsOne ? "the filter installed before it stays" : "none is installed, copying every packet"
                Log.sniffer.error("kernel filter rejected on \(interface, privacy: .public), \(left, privacy: .public): \(String(describing: error), privacy: .public)")
            }
            kernel.direction = nil
            kernel.refused = true
        }
    }

    /// Reads until the interface changes, the device fails, or stop is called.
    private func captureLoop(_ capture: any CaptureSource, interface: String, addresses: Set<IPAddress>, direction: CaptureFilter.Direction, kernel: KernelFilter, shouldStop: () -> Bool) -> CaptureEnd {
        /// The interface as last read, which the namer has whatever the kernel made of its filter.
        var direction = direction
        var kernel = kernel
        var namer = FlowNamer(localAddresses: addresses, resolvers: host.resolvers(),
                              hardwareAddress: direction.hardwareAddress, gatewayAtGroupAddress: direction.gatewayAtGroupAddress)
        // Every way out drops the namer, and with it the flows whose handshake was not read.
        defer {
            let events = namer.endCapture()
            if !events.isEmpty { onEvents(events) }
        }
        var lastInterfaceCheck = Date()
        var lastAddressCheck = Date()
        var lastAddressRefresh = Date()
        var lastHardwareCheck = Date.distantPast
        var lastExpire = Date.distantPast
        while !shouldStop() {
            var events: [FlowEvent] = []
            do {
                try capture.readPackets { timestamp, bytes in
                    guard let packet = Packet.parse(bytes, dlt: capture.dataLinkType) else { return }
                    // A packet between two addresses that are not ours means ours changed:
                    // refresh now rather than at the next check, or every flow until then
                    // goes unnamed.
                    if namer.endpointsUnknown(packet), Date().timeIntervalSince(lastAddressRefresh) >= Self.staleRefreshEvery {
                        namer.updateLocalAddresses(host.addresses(interface))
                        namer.updateResolvers(host.resolvers())
                        lastAddressRefresh = Date()
                        Log.sniffer.debug("refreshed local addresses on an unknown packet")
                        follow(capture, interface: interface, direction: &direction, kernel: &kernel, namer: &namer, readingGateway: false)
                    }
                    // A frame under this Mac's address from a hardware address that is not the
                    // interface's as last read: another host's, or this Mac's own after the
                    // address changed (Wi-Fi joining a network under another private address).
                    // Reading it again now tells which, so the first frame sent from a new
                    // address is already read as sent.
                    if namer.hardwareSourceUnknown(packet), Date().timeIntervalSince(lastHardwareCheck) >= Self.staleRefreshEvery {
                        lastHardwareCheck = Date()
                        follow(capture, interface: interface, direction: &direction, kernel: &kernel, namer: &namer, readingGateway: false)
                    }
                    events += namer.observe(packet, at: timestamp)
                }
            } catch {
                Log.sniffer.error("packet read failed: \(String(describing: error), privacy: .public)")
                return .readFailed(error as? CaptureError ?? .read(errno: EIO))
            }
            let now = Date()
            if now.timeIntervalSince(lastExpire) >= Self.expireEvery {
                events += namer.expire(now: now.timeIntervalSince1970)
                lastExpire = now
            }
            if !events.isEmpty { onEvents(events) }
            let interfaceCheckDue = now.timeIntervalSince(lastInterfaceCheck) >= host.interfaceCheckEvery
            if interfaceCheckDue {
                lastInterfaceCheck = now
                if let current = host.primaryInterface(), current != interface {
                    Log.sniffer.info("default route moved to \(current, privacy: .public); reopening")
                    return .moved
                }
            }
            if interfaceCheckDue || now.timeIntervalSince(lastAddressCheck) >= host.addressCheckEvery {
                lastAddressCheck = now
                // An address the interface has gained is this Mac's from here on; a packet
                // sent from it tells sooner, a reply sent to it does not. The address it had
                // on the network before goes after two checks without it, and one with
                // nothing in its place after a minute of them. That minute is counted on the
                // clock that stops while the Mac sleeps: time asleep is not time checked.
                namer.followLocalAddresses(host.addresses(interface), at: ProcessInfo.processInfo.systemUptime)
                follow(capture, interface: interface, direction: &direction, kernel: &kernel, namer: &namer, readingGateway: interfaceCheckDue)
                // A new address comes with a network whose resolvers the system names a
                // moment later, and once the address is known no packet prompts a reading,
                // so they are read at each check of the interface.
                if interfaceCheckDue { namer.updateResolvers(host.resolvers()) }
            }
        }
        return .stopped
    }

    /// Brings the kernel filter and the namer to the interface's hardware address as it is
    /// now, and the filter to the namer's addresses: after every change to those, so that the
    /// two tell direction alike. A rotated private Wi-Fi address or a renumbered tunnel would
    /// make the filter class every outbound packet as inbound and drop it. The gateway's
    /// hardware address is read again only at a check of the interface: a packet can prompt
    /// this call, and a host on the network must not be able to prompt a reading of the
    /// neighbour table. The namer follows
    /// the interface whether or not the kernel takes the new filter, and a filter the kernel
    /// refused, at the open or since, is given to it again here.
    private func follow(_ capture: any CaptureSource, interface: String, direction known: inout CaptureFilter.Direction, kernel: inout KernelFilter, namer: inout FlowNamer, readingGateway: Bool) {
        let atGroup = readingGateway ? gatewayAtGroupAddress(capture, interface: interface) : known.gatewayAtGroupAddress
        let direction = direction(for: capture, interface: interface, addresses: namer.localAddresses, gatewayAtGroupAddress: atGroup)
        if direction != known {
            Log.sniffer.notice("\(interface, privacy: .public) changed its addresses, or its gateway's; rebuilding the kernel filter")
            namer.updateHardwareAddress(direction.hardwareAddress, gatewayAtGroupAddress: direction.gatewayAtGroupAddress)
            known = direction
        }
        if kernel.direction != direction { installFilter(on: capture, direction: direction, interface: interface, kernel: &kernel) }
    }

    /// The wait of `seconds` before the next try at opening a capture, begun with the default
    /// route on `interface` or, with nil, with no default route to open one on. It ends early
    /// when the route, read at each `interfaceCheckEvery`, is no longer that: there is then
    /// something else to open. While the route stays, the wait runs its length, so a device
    /// that cannot be opened is asked for no more often. A stop ends it at once.
    private func waitToOpen(after interface: String?, for seconds: TimeInterval = retryAfter, stop: Stop) {
        let deadline = Date().addingTimeInterval(seconds)
        var nextCheck = Date().addingTimeInterval(host.interfaceCheckEvery)
        while !stop.isRequested, Date() < deadline {
            stop.wait(until: min(deadline, nextCheck))
            guard !stop.isRequested, Date() >= nextCheck else { continue }
            let current = host.primaryInterface()
            if current != interface {
                Log.sniffer.notice("the default route is now on \(current ?? "no interface", privacy: .public); trying without the rest of the wait")
                return
            }
            nextCheck = Date().addingTimeInterval(host.interfaceCheckEvery)
        }
    }
}
