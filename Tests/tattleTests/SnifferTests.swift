import CPacketCapture
import os
import XCTest
@testable import tattle

final class SnifferTests: XCTestCase {
    /// A record of no length would leave the walk where it is, and the read loop would spin.
    /// A real Ethernet record has a header length of 18, below the struct's 20, and still walks.
    func testTheCaptureWalkEndsAtARecordThatWouldNotAdvance() {
        var buffer = [UInt8](repeating: 0, count: 64)
        var timestamp = 0.0, dataOffset = 0, next = 0
        var caplen: UInt32 = 0
        XCTAssertEqual(tattle_capture_next(buffer, buffer.count, 0, &timestamp, &dataOffset, &caplen, &next), 0)

        withUnsafeBytes(of: UInt32(10).littleEndian) { buffer.replaceSubrange(8..<12, with: $0) }  // bh_caplen
        withUnsafeBytes(of: UInt16(18).littleEndian) { buffer.replaceSubrange(16..<18, with: $0) }  // bh_hdrlen
        XCTAssertEqual(tattle_capture_next(buffer, buffer.count, 0, &timestamp, &dataOffset, &caplen, &next), 1)
        XCTAssertEqual(dataOffset, 18)
        XCTAssertEqual(caplen, 10)
        XCTAssertEqual(next, 28)
    }

    /// ADR-0003: other software can have made the devices readable, and then Tattle opens one
    /// itself, with no broker or with one that gives it nothing.
    func testTheDeviceIsOpenedWhenThereIsNoBrokerOrItGivesNoCapture() throws {
        let refused: () throws -> String = { throw CaptureBroker.RequestError.refused }
        let unreadable: () throws -> String = { throw CaptureError.open(errno: EACCES) }
        XCTAssertEqual(try PacketCapture.obtain(broker: { "broker" }, device: { "device" }), "broker")
        XCTAssertEqual(try PacketCapture.obtain(broker: nil, device: { "device" }), "device")
        XCTAssertEqual(try PacketCapture.obtain(broker: refused, device: { "device" }), "device")
        XCTAssertThrowsError(try PacketCapture.obtain(broker: refused, device: unreadable)) {
            XCTAssertEqual($0 as? CaptureError, .broker(.refused), "what the broker said, not that the device is root's")
        }
        XCTAssertThrowsError(try PacketCapture.obtain(broker: nil, device: unreadable)) {
            XCTAssertEqual($0 as? CaptureError, .open(errno: EACCES))
        }
    }

    private func eventually(within seconds: TimeInterval = 3, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() && Date() < deadline { usleep(20_000) }
        return condition()
    }

    /// A capture that keeps the filters installed on it, and refuses the installs whose
    /// numbers it is given, counted from 1, as the kernel refuses a program.
    private final class FakeCapture: CaptureSource, @unchecked Sendable {
        let dataLinkType: UInt32
        private let refused: Set<Int>
        private let state = OSAllocatedUnfairLock<(attempts: Int, filters: [CaptureFilter])>(initialState: (0, []))
        init(linkType: UInt32, refusing: Set<Int> = []) {
            dataLinkType = linkType
            refused = refusing
        }
        var installed: [CaptureFilter] { state.withLock { $0.filters } }
        var attempts: Int { state.withLock { $0.attempts } }
        func install(_ filter: CaptureFilter) throws {
            let taken = state.withLock { state -> Bool in
                state.attempts += 1
                guard !refused.contains(state.attempts) else { return false }
                state.filters.append(filter)
                return true
            }
            if !taken { throw CaptureError.filterRejected(errno: EINVAL) }
        }
        func readPackets(_ handle: (Double, [UInt8]) -> Void) throws { usleep(10_000) }
    }

    /// The kernel filter tells outbound from the interface's hardware address, or on a tunnel
    /// from its addresses. When either changes under an open capture (a private Wi-Fi address
    /// rotates, a tunnel is renumbered) the old test would class every outbound packet as
    /// inbound and drop it, so the filter is rebuilt.
    func testTheFilterFollowsTheInterfacesAddresses() {
        let first: [UInt8] = [0x2a, 0, 0, 0, 0, 1], rotated: [UInt8] = [0x2a, 0, 0, 0, 0, 2]
        let mac = OSAllocatedUnfairLock(initialState: first)
        let readings = OSAllocatedUnfairLock(initialState: 0)
        let ethernet = FakeCapture(linkType: PacketCapture.linkEthernet)
        let wifi = Sniffer(open: { _ in ethernet },
                           host: Sniffer.Host(primaryInterface: { "en0" }, hardwareAddress: { _ in
                                                  readings.withLock { $0 += 1 }
                                                  return mac.withLock { $0 }
                                              }, gatewayHardwareAddresses: { _ in [] },
                                              addresses: { _ in [] }, interfaceCheckEvery: 0.05),
                           onEvents: { _ in }, onStatus: { _ in })
        defer { wifi.stop() }
        wifi.start()
        XCTAssertTrue(eventually(within: 30) { ethernet.installed.count >= 1 })
        mac.withLock { $0 = rotated }
        XCTAssertTrue(eventually(within: 30) { ethernet.installed.count >= 2 }, "rebuilt for the new hardware address")
        let rebuilt = readings.withLock { $0 }
        XCTAssertTrue(eventually(within: 30) { readings.withLock { $0 } >= rebuilt + 6 }, "six more checks of the interface")
        let byHardwareAddress = [first, rotated].map { CaptureFilter.program(linkType: PacketCapture.linkEthernet, direction: .hardwareAddress($0)) }
        XCTAssertEqual(ethernet.installed, byHardwareAddress, "one for each address, and not again while nothing changed")

        let address = OSAllocatedUnfairLock(initialState: IPAddress(bytes: [10, 8, 0, 2]))
        let tunnel = FakeCapture(linkType: PacketCapture.linkNull)
        let vpn = Sniffer(open: { _ in tunnel },
                          host: Sniffer.Host(primaryInterface: { "utun4" }, hardwareAddress: { _ in nil },
                                             addresses: { _ in [address.withLock { $0 }] }, interfaceCheckEvery: 0.05),
                          onEvents: { _ in }, onStatus: { _ in })
        defer { vpn.stop() }
        vpn.start()
        XCTAssertTrue(eventually(within: 30) { tunnel.installed.count >= 1 })
        address.withLock { $0 = IPAddress(bytes: [10, 8, 0, 3]) }
        // The second filter stands only until the next check, so what was installed is read
        // once the third is in.
        XCTAssertTrue(eventually(within: 30) { tunnel.installed.count >= 3 }, "rebuilt for the tunnel's new address, and again once a second check lacked the old one")
        let bySourceAddresses = [[[10, 8, 0, 2]], [[10, 8, 0, 2], [10, 8, 0, 3]], [[10, 8, 0, 3]]].map {
            CaptureFilter.program(linkType: PacketCapture.linkNull, direction: .sourceAddresses($0))
        }
        XCTAssertEqual(tunnel.installed, bySourceAddresses, "the new address beside the one it had, which a single reading may lack, then the new one alone")
    }

    /// A program the kernel refuses leaves the capture with the filter it had: at an open
    /// none, and at a rebuild the one built for the addresses the interface has left, which
    /// drops what this Mac sends. The install is tried again at each check of the interface's
    /// addresses until the kernel takes it.
    func testAFilterTheKernelRefusesIsInstalledAgainAtTheNextCheck() {
        let mac = OSAllocatedUnfairLock(initialState: Self.first)
        func sniffer(on capture: FakeCapture) -> Sniffer {
            Sniffer(open: { _ in capture },
                    host: Sniffer.Host(primaryInterface: { "en0" }, hardwareAddress: { _ in mac.withLock { $0 } }, gatewayHardwareAddresses: { _ in [] },
                                       addresses: { _ in [] }, interfaceCheckEvery: 0.05),
                    onEvents: { _ in }, onStatus: { _ in })
        }
        let rebuilt = FakeCapture(linkType: PacketCapture.linkEthernet, refusing: [2])
        let wifi = sniffer(on: rebuilt)
        wifi.start()
        XCTAssertTrue(eventually { rebuilt.installed.count == 1 })
        mac.withLock { $0 = Self.rotated }
        XCTAssertTrue(eventually { rebuilt.installed.count == 2 }, "the rebuild the kernel refused was tried again")
        XCTAssertEqual(rebuilt.installed.last, CaptureFilter.program(linkType: PacketCapture.linkEthernet, direction: .hardwareAddress(Self.rotated)))
        usleep(300_000)  // six more checks of the interface
        wifi.stop()
        XCTAssertEqual(rebuilt.attempts, 3, "and not again once the kernel took it")

        let opened = FakeCapture(linkType: PacketCapture.linkEthernet, refusing: [1])
        let second = sniffer(on: opened)
        defer { second.stop() }
        second.start()
        XCTAssertTrue(eventually { opened.installed.count == 1 }, "the filter refused when the capture opened was tried again")
        XCTAssertEqual(opened.installed.last, CaptureFilter.program(linkType: PacketCapture.linkEthernet, direction: .hardwareAddress(Self.rotated)))
    }

    /// When the interface's addresses become too many for one program, everything is copied
    /// and the parsers do the dropping. The filter built for the fewer addresses must not
    /// stay: it drops what this Mac sends from the ones it lacks.
    func testAddressesTooManyForAProgramReplaceTheFilterWithOneThatCopiesEverything() throws {
        let first = IPAddress(bytes: [0xfd, 0] + [UInt8](repeating: 0, count: 13) + [1])
        let many = Set((1...200).map { IPAddress(bytes: [0xfd, 0] + [UInt8](repeating: 0, count: 13) + [UInt8($0)]) })
        XCTAssertNil(CaptureFilter.program(linkType: PacketCapture.linkNull, direction: .sourceAddresses(many.map(\.bytes))), "too many for one program")
        let addresses = OSAllocatedUnfairLock<Set<IPAddress>>(initialState: [first])
        let tunnel = FakeCapture(linkType: PacketCapture.linkNull)
        let vpn = Sniffer(open: { _ in tunnel },
                          host: Sniffer.Host(primaryInterface: { "utun4" }, hardwareAddress: { _ in nil },
                                             addresses: { _ in addresses.withLock { $0 } }, interfaceCheckEvery: 0.05),
                          onEvents: { _ in }, onStatus: { _ in })
        defer { vpn.stop() }
        vpn.start()
        XCTAssertTrue(eventually { tunnel.installed.count == 1 })
        /// A null-link IPv6 frame carrying a TCP segment.
        func segment(from source: IPAddress, to destination: IPAddress, flags: UInt8, payload: Int) -> [UInt8] {
            [30, 0, 0, 0, 0x60, 0, 0, 0, 0, UInt8(20 + payload), 6, 64] + source.bytes + destination.bytes
                + [0xc3, 0x50, 0x01, 0xbb, 0, 0, 0, 1, 0, 0, 0, 0, 0x50, flags, 0xff, 0xff, 0, 0, 0, 0] + [UInt8](repeating: 0x16, count: payload)
        }
        let peer = IPAddress(bytes: [0x20, 0x01, 0x0d, 0xb8] + [UInt8](repeating: 0, count: 11) + [7])
        let last = IPAddress(bytes: [0xfd, 0] + [UInt8](repeating: 0, count: 13) + [200])
        let sent = segment(from: last, to: peer, flags: 0x02, payload: 0), received = segment(from: peer, to: last, flags: 0x18, payload: 100)
        XCTAssertEqual(CaptureFilterTests.Interpreter.run(try XCTUnwrap(tunnel.installed.last), on: sent), 0, "the first filter knows one address")

        addresses.withLock { $0 = many }
        XCTAssertTrue(eventually { tunnel.installed.count == 2 }, "the filter for the one address was replaced")
        let replacement = try XCTUnwrap(tunnel.installed.last)
        XCTAssertEqual(CaptureFilterTests.Interpreter.run(replacement, on: sent), CaptureFilter.snapLength, "a SYN from an address gained is copied")
        XCTAssertEqual(CaptureFilterTests.Interpreter.run(replacement, on: received), CaptureFilter.snapLength, "and so is everything else")
    }

    /// A restart (after the broker is installed or removed) must end the old run: a run left
    /// going keeps its own capture device and reports every flow a second time.
    func testRestartEndsThePreviousRunBeforeTheNextBegins() {
        let statuses = OSAllocatedUnfairLock<[Sniffer.Status]>(initialState: [])
        let sniffer = Sniffer(open: { _ in throw CaptureError.open(errno: EACCES) },
                              onEvents: { _ in },
                              onStatus: { status in statuses.withLock { $0.append(status) } })
        defer { sniffer.stop() }
        sniffer.start()
        XCTAssertTrue(eventually { !statuses.withLock { $0 }.isEmpty }, "the first run reports its failure")
        let failure = statuses.withLock { $0[0] }

        sniffer.stop()
        sniffer.start()
        XCTAssertTrue(eventually { statuses.withLock { $0 }.count >= 3 })
        XCTAssertEqual(Array(statuses.withLock { $0 }.prefix(3)), [failure, .stopped, failure],
                       "the first run stopped before the second reported")
    }

    /// With no default route, or a device that cannot be opened, the next try is half a
    /// minute away, so that a missing broker is not asked over and over. A route that comes
    /// back or moves to another interface meanwhile is something new to open, and waiting the
    /// rest out would only miss the connections opened until then.
    func testTheWaitForTheNextOpenEndsWhenTheRouteChanges() {
        let route = OSAllocatedUnfairLock<String?>(initialState: nil)
        let opens = OSAllocatedUnfairLock<[String]>(initialState: [])
        let statuses = OSAllocatedUnfairLock<[Sniffer.Status]>(initialState: [])
        let sniffer = Sniffer(open: { interface in
                                  opens.withLock { $0.append(interface) }
                                  guard interface != "en0" else { throw CaptureError.open(errno: EACCES) }
                                  return FakeCapture(linkType: PacketCapture.linkRaw)
                              },
                              host: Sniffer.Host(primaryInterface: { route.withLock { $0 } }, hardwareAddress: { _ in nil },
                                                 addresses: { _ in [Self.me] }, resolvers: { [] }, interfaceCheckEvery: 0.05),
                              onEvents: { _ in }, onStatus: { status in statuses.withLock { $0.append(status) } })
        defer { sniffer.stop() }
        sniffer.start()
        XCTAssertTrue(eventually { statuses.withLock { $0 } == [.unavailable(.noInterface)] })

        route.withLock { $0 = "en0" }
        XCTAssertTrue(eventually(within: 2) { opens.withLock { $0 } == ["en0"] }, "a route that came back is opened without the rest of the wait")
        XCTAssertTrue(eventually { statuses.withLock { $0 }.last == .unavailable(.open(errno: EACCES)) })
        usleep(300_000)  // six checks of the route
        XCTAssertEqual(opens.withLock { $0 }, ["en0"], "a device that cannot be opened is not tried again while the route stays on it")

        route.withLock { $0 = "en1" }
        XCTAssertTrue(eventually(within: 2) { statuses.withLock { $0 }.last == .capturing(interface: "en1") }, "nor does a route that moved wait")
        XCTAssertEqual(opens.withLock { $0 }, ["en0", "en1"])
    }

    /// A raw-IP capture whose reads fail, as a device does that went away under it.
    private final class Failing: CaptureSource, @unchecked Sendable {
        let dataLinkType = PacketCapture.linkRaw
        func install(_ filter: CaptureFilter) throws {}
        func readPackets(_ handle: (Double, [UInt8]) -> Void) throws { throw CaptureError.read(errno: ENXIO) }
    }

    /// A device that opens and then fails every read was reopened at once, over and over:
    /// thousands of broker requests a second. Each failure now waits before the next open,
    /// twice as long as the one before, says it is not capturing, and still ends at a stop.
    func testAFailedReadWaitsLongerEachTimeBeforeReopening() {
        let opens = OSAllocatedUnfairLock<[Date]>(initialState: [])
        let healthy = OSAllocatedUnfairLock(initialState: false)
        let working = FakeCapture(linkType: PacketCapture.linkRaw)
        let statuses = OSAllocatedUnfairLock<[Sniffer.Status]>(initialState: [])
        let sniffer = Sniffer(open: { _ in
                                  opens.withLock { $0.append(Date()) }
                                  return healthy.withLock { $0 } ? working : Failing()
                              },
                              host: Sniffer.Host(primaryInterface: { "en0" }, hardwareAddress: { _ in nil },
                                                 addresses: { _ in [Self.me] }, resolvers: { [] }, readRetryAfter: 0.1),
                              onEvents: { _ in }, onStatus: { status in statuses.withLock { $0.append(status) } })
        defer { sniffer.stop() }
        sniffer.start()
        // Opens at 0, then after waits of 0.1, 0.2, 0.4 and 0.8 s: four by 0.7 s, the fifth at 1.5 s.
        usleep(1_100_000)
        let times = opens.withLock { $0 }
        XCTAssertGreaterThanOrEqual(times.count, 3, "it keeps trying")
        XCTAssertLessThanOrEqual(times.count, 4, "but not at once: \(times.count) opens in 1.1 s")
        if times.count >= 4 {
            XCTAssertGreaterThan(times[3].timeIntervalSince(times[2]), 1.5 * times[1].timeIntervalSince(times[0]), "each wait is longer than the first")
        }
        let failed = Sniffer.Status.unavailable(.read(errno: ENXIO))
        XCTAssertEqual(Array(statuses.withLock { $0 }.prefix(4)), [.capturing(interface: "en0"), failed, .capturing(interface: "en0"), failed],
                       "while it waits it says why it is not capturing")

        healthy.withLock { $0 = true }
        // A capture whose read is about to fail is reported as capturing for a moment too, so
        // the wait is for the one that reads.
        XCTAssertTrue(eventually { !working.installed.isEmpty && statuses.withLock { $0 }.last == .capturing(interface: "en0") }, "a device that reads again is captured again")
        let settled = opens.withLock { $0 }.count
        usleep(300_000)
        XCTAssertEqual(opens.withLock { $0 }.count, settled, "and is not reopened")

        // A stop during a wait ends the run without waiting it out.
        healthy.withLock { $0 = false }
        let waiting = Sniffer(open: { _ in Failing() },
                              host: Sniffer.Host(primaryInterface: { "en0" }, hardwareAddress: { _ in nil },
                                                 addresses: { _ in [Self.me] }, resolvers: { [] }, readRetryAfter: 20),
                              onEvents: { _ in }, onStatus: { status in statuses.withLock { $0.append(status) } })
        statuses.withLock { $0 = [] }
        sniffer.stop()
        XCTAssertTrue(eventually { statuses.withLock { $0 }.last == .stopped })
        waiting.start()
        XCTAssertTrue(eventually { statuses.withLock { $0 }.last == failed }, "waiting 20 s to reopen")
        waiting.stop()
        XCTAssertTrue(eventually(within: 2) { statuses.withLock { $0 }.last == .stopped }, "stopped within the wait")
    }

    /// A read fails when its interface goes away, and the default route is by then often on
    /// another: a wait before reopening would only miss the connections opened meanwhile.
    /// The first failed read in a row reopens at once when the route has left the interface;
    /// the next one waits wherever the route is, or two interfaces failing by turns would be
    /// opened as fast as the broker answers.
    func testAFailedReadOnAnInterfaceTheRouteHasLeftReopensAtOnce() {
        let route = OSAllocatedUnfairLock(initialState: "utun4")
        let statuses = OSAllocatedUnfairLock<[Sniffer.Status]>(initialState: [])
        func host() -> Sniffer.Host {
            Sniffer.Host(primaryInterface: { route.withLock { $0 } }, hardwareAddress: { _ in nil },
                         addresses: { _ in [Self.me] }, resolvers: { [] }, readRetryAfter: 20)
        }
        let sniffer = Sniffer(open: { interface in
                                  guard interface == "utun4" else { return FakeCapture(linkType: PacketCapture.linkRaw) }
                                  route.withLock { $0 = "en0" }
                                  return Failing()
                              },
                              host: host(), onEvents: { _ in }, onStatus: { status in statuses.withLock { $0.append(status) } })
        sniffer.start()
        XCTAssertTrue(eventually { statuses.withLock { $0 }.last == .capturing(interface: "en0") }, "reopened where the route is, without the 20 s wait")
        XCTAssertEqual(statuses.withLock { $0 }, [.capturing(interface: "utun4"), .capturing(interface: "en0")], "and never said it was not capturing")
        sniffer.stop()

        route.withLock { $0 = "utun4" }
        let opens = OSAllocatedUnfairLock<[String]>(initialState: [])
        let byTurns = Sniffer(open: { interface in
                                  opens.withLock { $0.append(interface) }
                                  route.withLock { $0 = interface == "utun4" ? "en0" : "utun4" }
                                  return Failing()
                              },
                              host: host(), onEvents: { _ in }, onStatus: { _ in })
        defer { byTurns.stop() }
        byTurns.start()
        XCTAssertTrue(eventually { opens.withLock { $0 }.count >= 2 })
        usleep(500_000)
        XCTAssertEqual(opens.withLock { $0 }, ["utun4", "en0"], "the second failure in a row waits, though the route moved again")

        // No default route is not a route elsewhere: there is nothing to reopen at once. It
        // says there is no route, which is why the read failed, and looks again after the
        // wait, by when one is back here.
        let back = OSAllocatedUnfairLock<Date?>(initialState: nil)
        let stranded = OSAllocatedUnfairLock<[Sniffer.Status]>(initialState: [])
        let routeless = Sniffer(open: { interface in
                                    guard interface == "utun4" else { return FakeCapture(linkType: PacketCapture.linkRaw) }
                                    back.withLock { $0 = Date().addingTimeInterval(0.2) }
                                    return Failing()
                                },
                                host: Sniffer.Host(primaryInterface: { back.withLock { $0 }.map { Date() < $0 ? nil : "en0" } ?? "utun4" },
                                                   hardwareAddress: { _ in nil }, addresses: { _ in [Self.me] }, resolvers: { [] }, readRetryAfter: 0.4),
                                onEvents: { _ in }, onStatus: { status in stranded.withLock { $0.append(status) } })
        defer { routeless.stop() }
        routeless.start()
        XCTAssertTrue(eventually { stranded.withLock { $0 }.count >= 3 }, "it looks again after the short wait, not the long one for no interface")
        XCTAssertEqual(Array(stranded.withLock { $0 }.prefix(3)),
                       [.capturing(interface: "utun4"), .unavailable(.noInterface), .capturing(interface: "en0")],
                       "the missing route is what it reports, not the read that failed for it")
    }

    /// A read that fails with no default route waits before it looks again, longer at each
    /// failure in a row. A route that comes back meanwhile is something to open, as it is to
    /// the wait for the next open: the rest of the wait would only miss the connections
    /// opened until then.
    func testTheWaitAfterAFailedReadEndsWhenARouteComesBack() {
        let route = OSAllocatedUnfairLock<String?>(initialState: "utun4")
        let statuses = OSAllocatedUnfairLock<[Sniffer.Status]>(initialState: [])
        let sniffer = Sniffer(open: { interface in
                                  guard interface == "utun4" else { return FakeCapture(linkType: PacketCapture.linkRaw) }
                                  route.withLock { $0 = nil }
                                  return Failing()
                              },
                              host: Sniffer.Host(primaryInterface: { route.withLock { $0 } }, hardwareAddress: { _ in nil },
                                                 addresses: { _ in [Self.me] }, resolvers: { [] }, interfaceCheckEvery: 0.05, readRetryAfter: 20),
                              onEvents: { _ in }, onStatus: { status in statuses.withLock { $0.append(status) } })
        defer { sniffer.stop() }
        sniffer.start()
        let waiting: [Sniffer.Status] = [.capturing(interface: "utun4"), .unavailable(.noInterface)]
        XCTAssertTrue(eventually { statuses.withLock { $0 } == waiting }, "waiting 20 s to look again")
        usleep(300_000)  // six checks of the route
        XCTAssertEqual(statuses.withLock { $0 }, waiting, "and it waits while there is no route")

        route.withLock { $0 = "en0" }
        XCTAssertTrue(eventually(within: 2) { statuses.withLock { $0 }.last == .capturing(interface: "en0") }, "a route that came back is opened without the rest of the wait")
    }

    /// A read can fail with the default route still on its interface, and the wait before
    /// reopening grows to half a minute. A route that moves to another interface meanwhile,
    /// or goes, ends the wait as it ends the wait for the next open: there is then something
    /// else to open, or no route to say.
    func testTheWaitAfterAFailedReadEndsWhenTheRouteMoves() {
        func statuses(routeBecomes moved: String?) -> [Sniffer.Status] {
            let route = OSAllocatedUnfairLock<String?>(initialState: "en0")
            let statuses = OSAllocatedUnfairLock<[Sniffer.Status]>(initialState: [])
            let sniffer = Sniffer(open: { interface in
                                      if interface == "en0" { return Failing() }
                                      return FakeCapture(linkType: PacketCapture.linkRaw)
                                  },
                                  host: Sniffer.Host(primaryInterface: { route.withLock { $0 } }, hardwareAddress: { _ in nil },
                                                     addresses: { _ in [Self.me] }, resolvers: { [] }, interfaceCheckEvery: 0.05, readRetryAfter: 20),
                                  onEvents: { _ in }, onStatus: { status in statuses.withLock { $0.append(status) } })
            defer { sniffer.stop() }
            sniffer.start()
            let waiting: [Sniffer.Status] = [.capturing(interface: "en0"), .unavailable(.read(errno: ENXIO))]
            XCTAssertTrue(eventually { statuses.withLock { $0 } == waiting }, "waiting 20 s to reopen")
            usleep(300_000)  // six checks of the route
            XCTAssertEqual(statuses.withLock { $0 }, waiting, "and it waits while the route stays")
            route.withLock { $0 = moved }
            _ = eventually(within: 2) { statuses.withLock { $0 }.count >= 3 }
            return statuses.withLock { $0 }
        }
        XCTAssertEqual(statuses(routeBecomes: "en1").last, .capturing(interface: "en1"), "a route that moved is opened without the rest of the wait")
        XCTAssertEqual(statuses(routeBecomes: nil).last, .unavailable(.noInterface), "and one that went is said to be gone")
    }

    /// A run that waits to open a capture, or to reopen one after a failed read, sleeps until
    /// the wait is over, until its next look at the route, or until a stop. It slept in steps
    /// of half a second to look at its stop flag: two wakeups a second for as long as capture
    /// was unavailable, and a stop waited for the step to end.
    func testAStopEndsAWaitAtOnce() throws {
        /// How long a run that reported `waiting` takes to end, stopped 50 ms into its wait.
        func secondsToStop(waitingAs waiting: Sniffer.Status, open: @escaping Sniffer.Opener) -> TimeInterval? {
            let reports = OSAllocatedUnfairLock<[(status: Sniffer.Status, at: Date)]>(initialState: [])
            let sniffer = Sniffer(open: open,
                                  host: Sniffer.Host(primaryInterface: { "en0" }, hardwareAddress: { _ in nil },
                                                     addresses: { _ in [Self.me] }, resolvers: { [] }, readRetryAfter: 20),
                                  onEvents: { _ in }, onStatus: { status in reports.withLock { $0.append((status, Date())) } })
            defer { sniffer.stop() }
            sniffer.start()
            guard eventually({ reports.withLock { $0.last?.status } == waiting }) else { return nil }
            usleep(50_000)
            let asked = Date()
            sniffer.stop()
            guard eventually({ reports.withLock { $0.last?.status } == .stopped }) else { return nil }
            return reports.withLock { $0.last?.at }.map { $0.timeIntervalSince(asked) }
        }
        let toOpen = try XCTUnwrap(secondsToStop(waitingAs: .unavailable(.open(errno: EACCES))) { _ in throw CaptureError.open(errno: EACCES) })
        XCTAssertLessThan(toOpen, 0.25, "a stop ends the wait for the next open")
        let toReopen = try XCTUnwrap(secondsToStop(waitingAs: .unavailable(.read(errno: ENXIO))) { _ in Failing() })
        XCTAssertLessThan(toReopen, 0.25, "and the wait to reopen after a failed read")
    }

    /// A raw-IP capture that delivers its packets on the first read, then nothing.
    private final class OnePass: CaptureSource, @unchecked Sendable {
        let dataLinkType = PacketCapture.linkRaw
        private let packets: OSAllocatedUnfairLock<[[UInt8]]>
        init(_ packets: [[UInt8]]) { self.packets = OSAllocatedUnfairLock(initialState: packets) }
        func install(_ filter: CaptureFilter) throws {}
        func readPackets(_ handle: (Double, [UInt8]) -> Void) throws {
            for bytes in packets.withLock({ p in defer { p = [] }; return p }) { handle(Date().timeIntervalSince1970, bytes) }
            usleep(10_000)
        }
    }

    /// A run's flows end with it. One whose handshake was not read yet gets a reason when the
    /// capture stops or reopens, or its connection keeps neither a name nor a reason.
    func testFlowsPendingWhenARunEndsGetAReason() {
        let me = IPAddress(bytes: [192, 168, 1, 5])
        let remote = IPAddress(bytes: [203, 0, 113, 7])
        @Sendable func syn(from port: UInt16) -> [UInt8] {
            [0x45, 0, 0, 40, 0, 0, 0, 0, 64, 6, 0, 0] + me.bytes + remote.bytes
                + [UInt8(port >> 8), UInt8(port & 0xff), 0x01, 0xbb, 0, 0, 0, 1, 0, 0, 0, 0, 0x50, 0x02, 0xff, 0xff, 0, 0, 0, 0]
        }
        func key(_ port: UInt16) -> FlowKey { FlowKey(proto: .tcp, localPort: port, remote: remote, remotePort: 443) }
        let interface = OSAllocatedUnfairLock(initialState: "en0")
        let opens = OSAllocatedUnfairLock(initialState: 0)
        let events = OSAllocatedUnfairLock<[FlowEvent]>(initialState: [])
        let sniffer = Sniffer(open: { _ in OnePass([syn(from: opens.withLock { n in n += 1; return 50000 + UInt16(n) })]) },
                              host: Sniffer.Host(primaryInterface: { interface.withLock { $0 } }, hardwareAddress: { _ in nil },
                                                 addresses: { _ in [me] }, resolvers: { [] }, interfaceCheckEvery: 0.05),
                              onEvents: { new in events.withLock { $0 += new.undated } }, onStatus: { _ in })
        defer { sniffer.stop() }
        sniffer.start()
        XCTAssertTrue(eventually { events.withLock { $0 } == [FlowEvent(key: key(50001), kind: .opened, start: 0)] }, "the first run's flow opened")

        interface.withLock { $0 = "en1" }
        XCTAssertTrue(eventually { events.withLock { $0 }.count >= 3 })
        XCTAssertEqual(events.withLock { $0 }, [FlowEvent(key: key(50001), kind: .opened, start: 0), FlowEvent(key: key(50001), kind: .unnamed(.captureEnded), start: 0),
                                                 FlowEvent(key: key(50002), kind: .opened, start: 0)],
                       "the default route moved: the old run gave up on its flow before the new run opened one")

        sniffer.stop()
        XCTAssertTrue(eventually { events.withLock { $0 }.count >= 4 })
        XCTAssertEqual(events.withLock { $0 }.last, FlowEvent(key: key(50002), kind: .unnamed(.captureEnded), start: 0), "stopped")
    }

    /// A capture that delivers what the test feeds it: all of it, or with `filtering` what
    /// the filter installed when a frame is fed passes, as the kernel copies only that.
    private final class Fed: CaptureSource, @unchecked Sendable {
        let dataLinkType: UInt32
        private let filtering: Bool
        private let state = OSAllocatedUnfairLock<(packets: [(at: Double, bytes: [UInt8])], filter: CaptureFilter?)>(initialState: ([], nil))
        init(linkType: UInt32, filtering: Bool = false) {
            dataLinkType = linkType
            self.filtering = filtering
        }
        /// `secondsAgo` dates the frames' capture that long before now.
        func feed(_ frames: [[UInt8]], secondsAgo: Double = 0) {
            let at = Date().timeIntervalSince1970 - secondsAgo
            state.withLock { state in
                let passed = frames.filter { frame in state.filter.map { CaptureFilterTests.Interpreter.run($0, on: frame) != 0 } ?? true }
                state.packets += passed.map { (at, $0) }
            }
        }
        func install(_ filter: CaptureFilter) throws {
            if filtering { state.withLock { $0.filter = filter } }
        }
        func readPackets(_ handle: (Double, [UInt8]) -> Void) throws {
            for packet in state.withLock({ s in defer { s.packets = [] }; return s.packets }) { handle(packet.at, packet.bytes) }
            usleep(10_000)
        }
    }

    /// What a sniffer on en0 reports for a DNS reply from `resolver`, a host on the link, to
    /// `mine`, and then this Mac's SYN to the address the reply names. Any other interface of
    /// this Mac holds `elsewhere`, for a sniffer that asked.
    private func eventsAfterAReply(from resolver: IPAddress, to mine: IPAddress, elsewhere: Set<IPAddress>) -> [FlowEvent] {
        let mac = Self.first
        let reply = Self.reply(from: resolver, to: mine)
        let own: Set<IPAddress> = [Self.me, mine]

        let capture = Fed(linkType: PacketCapture.linkEthernet)
        let events = OSAllocatedUnfairLock<[FlowEvent]>(initialState: [])
        let sniffer = Sniffer(open: { _ in capture },
                              host: Sniffer.Host(primaryInterface: { "en0" }, hardwareAddress: { _ in mac }, gatewayHardwareAddresses: { _ in [] },
                                                 addresses: { $0 == "en0" ? own : elsewhere }, resolvers: { [resolver] }),
                              onEvents: { new in events.withLock { $0 += new.undated } }, onStatus: { _ in })
        defer { sniffer.stop() }
        sniffer.start()
        capture.feed([Self.query(from: mine, to: resolver), reply])
        // Opened long enough ago for the DNS fallback to be due at the next pass.
        capture.feed([Self.syn(from: mac, port: 50001)], secondsAgo: FlowNamer.dnsFallbackAfter + 1)
        _ = eventually { events.withLock { $0 }.count >= 2 }
        return events.withLock { $0 }
    }

    /// An Ethernet frame from the interface at `first`, carrying the query from `mine` to
    /// `resolver` that `reply(from:to:)` answers.
    private static func query(from mine: IPAddress, to resolver: IPAddress) -> [UInt8] {
        let question: [UInt8] = [0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0, 3, 0x63, 0x64, 0x6e, 7, 0x65, 0x78, 0x61, 0x6d, 0x70, 0x6c, 0x65, 3, 0x6e, 0x65, 0x74, 0, 0, 1, 0, 1]
        let datagram: [UInt8] = [0xea, 0x60, 0, 53, 0, UInt8(8 + question.count), 0, 0] + question
        let header: [UInt8] = resolver.isV4
            ? [0x08, 0x00, 0x45, 0, 0, UInt8(20 + datagram.count), 0, 0, 0, 0, 64, 17, 0, 0]
            : [0x86, 0xdd, 0x60, 0, 0, 0, 0, UInt8(datagram.count), 17, 64]
        return other + first + header + mine.bytes + resolver.bytes + datagram
    }

    /// An Ethernet frame from another host to the interface at `first`, carrying a DNS reply
    /// from `resolver` to `mine` that names `remote` cdn.example.net.
    private static func reply(from resolver: IPAddress, to mine: IPAddress) -> [UInt8] {
        let answer: [UInt8] = [0x12, 0x34, 0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0, 3, 0x63, 0x64, 0x6e, 7, 0x65, 0x78, 0x61, 0x6d, 0x70, 0x6c, 0x65, 3, 0x6e, 0x65, 0x74, 0, 0, 1, 0, 1,
                               0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 0x3c, 0, 4] + remote.bytes
        let datagram: [UInt8] = [0, 53, 0xea, 0x60, 0, UInt8(8 + answer.count), 0, 0] + answer
        let header: [UInt8] = resolver.isV4
            ? [0x08, 0x00, 0x45, 0, 0, UInt8(20 + datagram.count), 0, 0, 0, 0, 64, 17, 0, 0]
            : [0x86, 0xdd, 0x60, 0, 0, 0, 0, UInt8(datagram.count), 17, 64]
        return first + other + header + resolver.bytes + mine.bytes + datagram
    }

    /// The interface's addresses are read every second and at each check of the interface,
    /// and the resolvers at each check.
    /// An address it has gained is this Mac's from then on, and the resolvers of the network
    /// it came with are known once the system has them. An address a reading lacks is kept
    /// while the reading shows no other of its family in its place: Wi-Fi between networks
    /// has none for a moment, and one being renewed has only its link-local address.
    func testTheNamerFollowsTheInterfacesAddresses() {
        let gained = IPAddress(bytes: [192, 168, 1, 6]), linkLocal = IPAddress(bytes: [0xfe, 0x80] + [UInt8](repeating: 0, count: 12) + [0xab, 0xcd])
        let resolver = IPAddress(bytes: [192, 168, 1, 1]), newResolver = IPAddress(bytes: [192, 168, 1, 2])
        let own = OSAllocatedUnfairLock<Set<IPAddress>>(initialState: [Self.me])
        let resolvers = OSAllocatedUnfairLock<Set<IPAddress>>(initialState: [resolver])
        // Readings of the interface that lacked the address this Mac's SYNs come from, and
        // readings that held the address gained.
        let readingsWithout = OSAllocatedUnfairLock(initialState: 0)
        let readingsWithGained = OSAllocatedUnfairLock(initialState: 0)
        let capture = Fed(linkType: PacketCapture.linkEthernet)
        let events = OSAllocatedUnfairLock<[FlowEvent]>(initialState: [])
        let sniffer = Sniffer(open: { _ in capture },
                              host: Sniffer.Host(primaryInterface: { "en0" }, hardwareAddress: { _ in Self.first }, gatewayHardwareAddresses: { _ in [] },
                                                 addresses: { _ in
                                                     let now = own.withLock { $0 }
                                                     if !now.contains(Self.me) { readingsWithout.withLock { $0 += 1 } }
                                                     if now.contains(gained) { readingsWithGained.withLock { $0 += 1 } }
                                                     return now
                                                 }, resolvers: { resolvers.withLock { $0 } }, interfaceCheckEvery: 0.05),
                              onEvents: { new in events.withLock { $0 += new.undated } }, onStatus: { _ in })
        defer { sniffer.stop() }
        sniffer.start()
        capture.feed([Self.syn(from: Self.first, port: 50000)])
        XCTAssertTrue(eventually { events.withLock { $0 } == [Self.opened(50000)] }, "the capture is reading, with the interface's address")

        let v4LinkLocal = IPAddress(bytes: [169, 254, 20, 7]), v6 = IPAddress(bytes: [0x20, 0x01, 0x0d, 0xb8] + [UInt8](repeating: 0, count: 11) + [9])
        for (reading, port, state) in [(Set<IPAddress>(), UInt16(50001), "no address"), ([linkLocal, v4LinkLocal], UInt16(50002), "only its link-local addresses"),
                                       ([linkLocal, v6], UInt16(50003), "only IPv6 addresses")] {
            let before = readingsWithout.withLock { $0 }
            own.withLock { $0 = reading }
            XCTAssertTrue(eventually { readingsWithout.withLock { $0 } >= before + 2 }, "the interface was read with \(state)")
            capture.feed([Self.syn(from: Self.first, port: port)])
            XCTAssertTrue(eventually { events.withLock { $0 }.contains(Self.opened(port)) }, "the address read before still counts with \(state)")
        }

        // This Mac's SYNs keep coming from the address the namer knows, so only a check of the
        // interface can teach it the address gained, which the new network's resolver replies
        // to. The system says who that resolver is a moment after the address is there.
        own.withLock { $0 = [Self.me, gained] }
        XCTAssertTrue(eventually { readingsWithGained.withLock { $0 } >= 2 }, "the interface was read with the address gained")
        resolvers.withLock { $0 = [newResolver] }
        func named() -> Bool { events.withLock { $0 }.contains { $0.kind == .named("cdn.example.net", .dns) } }
        var port: UInt16 = 50100
        let deadline = Date().addingTimeInterval(10)
        while !named(), Date() < deadline {
            port += 1
            capture.feed([Self.query(from: gained, to: newResolver), Self.reply(from: newResolver, to: gained)])
            // Opened long enough ago for the DNS fallback to be due at the next pass.
            capture.feed([Self.syn(from: Self.first, port: port)], secondsAgo: FlowNamer.dnsFallbackAfter + 1)
            usleep(50_000)
        }
        XCTAssertTrue(named(), "the new resolver's reply to the address gained was read")
    }

    /// However long a capture has been open, a reading that finds the interface with only its
    /// link-local address costs this Mac's address nothing: the address is this Mac's until no
    /// check has found it for a minute, counted from the last check that did and not from the
    /// capture's start, and no reading made by the clock alone replaces the set.
    /// Opt-in, since it waits a minute of capture out: set TATTLE_SNIFFER_MINUTE.
    func testAMinuteIntoACaptureAReadingThatLacksAnAddressKeepsIt() throws {
        guard ProcessInfo.processInfo.environment["TATTLE_SNIFFER_MINUTE"] != nil else {
            throw XCTSkip("set TATTLE_SNIFFER_MINUTE to wait out a minute of capture")
        }
        let linkLocal = IPAddress(bytes: [0xfe, 0x80] + [UInt8](repeating: 0, count: 12) + [0xab, 0xcd])
        let own = OSAllocatedUnfairLock<Set<IPAddress>>(initialState: [Self.me])
        let readingsWithout = OSAllocatedUnfairLock(initialState: 0)
        let capture = Fed(linkType: PacketCapture.linkEthernet)
        let events = OSAllocatedUnfairLock<[FlowEvent]>(initialState: [])
        let sniffer = Sniffer(open: { _ in capture },
                              host: Sniffer.Host(primaryInterface: { "en0" }, hardwareAddress: { _ in Self.first }, gatewayHardwareAddresses: { _ in [] },
                                                 addresses: { _ in
                                                     let now = own.withLock { $0 }
                                                     if !now.contains(Self.me) { readingsWithout.withLock { $0 += 1 } }
                                                     return now
                                                 }, resolvers: { [] }, interfaceCheckEvery: 3600, addressCheckEvery: 0.25),
                              onEvents: { new in events.withLock { $0 += new.undated } }, onStatus: { _ in })
        defer { sniffer.stop() }
        sniffer.start()
        capture.feed([Self.syn(from: Self.first, port: 50000)])
        XCTAssertTrue(eventually { events.withLock { $0 } == [Self.opened(50000)] }, "the capture is reading, with the interface's address")

        // The checks find the address for most of a minute, then lack it past the minute's end.
        sleep(50)
        own.withLock { $0 = [linkLocal] }
        sleep(12)
        XCTAssertGreaterThan(readingsWithout.withLock { $0 }, 2, "the interface was read without the address")
        capture.feed([Self.syn(from: Self.first, port: 50001)])
        XCTAssertTrue(eventually { events.withLock { $0 }.contains(Self.opened(50001)) }, "the address the checks found seconds ago is still this Mac's")
    }

    /// Over a minute after the interface lost its address, with only one it gave itself in
    /// its place, the address is no longer this Mac's: a host that has it by then and
    /// connects to this Mac is a peer that connected in.
    /// Opt-in, since it waits that minute out: set TATTLE_SNIFFER_MINUTE.
    func testAnAddressTheInterfaceLostOverAMinuteAgoStopsBeingThisMacs() throws {
        guard ProcessInfo.processInfo.environment["TATTLE_SNIFFER_MINUTE"] != nil else {
            throw XCTSkip("set TATTLE_SNIFFER_MINUTE to wait out a minute of capture")
        }
        let selfAssigned = IPAddress(bytes: [169, 254, 20, 7])
        let own = OSAllocatedUnfairLock<Set<IPAddress>>(initialState: [Self.me])
        let capture = Fed(linkType: PacketCapture.linkEthernet)
        let events = OSAllocatedUnfairLock<[FlowEvent]>(initialState: [])
        let sniffer = Sniffer(open: { _ in capture },
                              host: Sniffer.Host(primaryInterface: { "en0" }, hardwareAddress: { _ in Self.first }, gatewayHardwareAddresses: { _ in [] },
                                                 addresses: { _ in own.withLock { $0 } }, resolvers: { [] }, interfaceCheckEvery: 3600, addressCheckEvery: 0.25),
                              onEvents: { new in events.withLock { $0 += new.undated } }, onStatus: { _ in })
        defer { sniffer.stop() }
        sniffer.start()
        capture.feed([Self.syn(from: Self.first, port: 50000)])
        XCTAssertTrue(eventually { events.withLock { $0 } == [Self.opened(50000)] }, "the capture is reading, with the interface's address")

        own.withLock { $0 = [selfAssigned] }
        sleep(62)
        // This Mac's SYN-ACK to the host that has the address now, at a port it listens on.
        let synAck: [UInt8] = Self.other + Self.first + [0x08, 0x00, 0x45, 0, 0, 40, 0, 0, 0, 0, 64, 6, 0, 0] + selfAssigned.bytes + Self.me.bytes
            + [0xc3, 0x51, 0xc7, 0x38, 0, 0, 0, 1, 0, 0, 0, 2, 0x50, 0x12, 0xff, 0xff, 0, 0, 0, 0]
        capture.feed([synAck])
        let accepted = FlowEvent(key: FlowKey(proto: .tcp, localPort: 50001, remote: Self.me, remotePort: 51000), kind: .accepted, start: 0)
        XCTAssertTrue(eventually { events.withLock { $0 }.contains(accepted) }, "the host at the address this Mac lost connected in")
    }

    /// On another network the interface has another address, and the one it had can be
    /// another host's there: the resolver's, as when both networks number their router the
    /// same and this Mac held that address on a third. Once two checks in a row have found
    /// the interface without the old address and with a new one, it is no longer this Mac's,
    /// and what comes from it is read as another host's.
    func testAnAddressLeftOnAnotherNetworkStopsBeingThisMacs() {
        let moved = IPAddress(bytes: [192, 168, 7, 20])
        let own = OSAllocatedUnfairLock<Set<IPAddress>>(initialState: [Self.me])
        let resolvers = OSAllocatedUnfairLock<Set<IPAddress>>(initialState: [IPAddress(bytes: [192, 168, 1, 1])])
        let readingsAfterTheMove = OSAllocatedUnfairLock(initialState: 0)
        let capture = Fed(linkType: PacketCapture.linkEthernet)
        let events = OSAllocatedUnfairLock<[FlowEvent]>(initialState: [])
        let sniffer = Sniffer(open: { _ in capture },
                              host: Sniffer.Host(primaryInterface: { "en0" }, hardwareAddress: { _ in Self.first }, gatewayHardwareAddresses: { _ in [] },
                                                 addresses: { _ in
                                                     let now = own.withLock { $0 }
                                                     if now.contains(moved) { readingsAfterTheMove.withLock { $0 += 1 } }
                                                     return now
                                                 }, resolvers: { resolvers.withLock { $0 } }, interfaceCheckEvery: 0.05),
                              onEvents: { new in events.withLock { $0 += new.undated } }, onStatus: { _ in })
        defer { sniffer.stop() }
        sniffer.start()
        capture.feed([Self.syn(from: Self.first, port: 50000)])
        XCTAssertTrue(eventually { events.withLock { $0 } == [Self.opened(50000)] }, "the capture is reading, with the interface's address")

        // The new network's resolver holds the address this Mac had on the old one. Nothing
        // is fed until the new address has been read, so that no packet from an address not
        // yet known prompts a reading that replaces the whole set.
        own.withLock { $0 = [moved] }
        resolvers.withLock { $0 = [Self.me] }
        XCTAssertTrue(eventually { readingsAfterTheMove.withLock { $0 } >= 4 }, "the interface was read with its new address")
        func named() -> Bool { events.withLock { $0 }.contains { $0.kind == .named("cdn.example.net", .dns) } }
        var port: UInt16 = 50100
        let deadline = Date().addingTimeInterval(5)
        while !named(), Date() < deadline {
            port += 1
            capture.feed([Self.query(from: moved, to: Self.me), Self.reply(from: Self.me, to: moved)])
            // Opened long enough ago for the DNS fallback to be due at the next pass.
            capture.feed([Self.syn(from: Self.first, address: moved, port: port)], secondsAgo: FlowNamer.dnsFallbackAfter + 1)
            usleep(50_000)
        }
        XCTAssertTrue(named(), "the reply from the resolver at the address this Mac held before was read")
    }

    private static let namedByDNS: [FlowEvent] = {
        let key = FlowKey(proto: .tcp, localPort: 50001, remote: remote, remotePort: 443)
        return [FlowEvent(key: key, kind: .opened, start: 0), FlowEvent(key: key, kind: .named("cdn.example.net", .dns), start: 0)]
    }()

    /// The namer is given the capture interface's addresses and no other interface's, since an
    /// address another one holds can be another host's on this link. Loopback holds fe80::1,
    /// and so do many routers, which answer DNS from it.
    func testARouterAtLoopbacksLinkLocalAddressNamesAFlowByDNS() {
        let router = IPAddress(bytes: [0xfe, 0x80] + [UInt8](repeating: 0, count: 13) + [1])
        let mine = IPAddress(bytes: [0xfe, 0x80] + [UInt8](repeating: 0, count: 12) + [0xab, 0xcd])
        let loopback: Set<IPAddress> = [router, IPAddress(bytes: [127, 0, 0, 1]), IPAddress(bytes: [UInt8](repeating: 0, count: 15) + [1])]
        XCTAssertEqual(eventsAfterAReply(from: router, to: mine, elsewhere: loopback), Self.namedByDNS)
    }

    /// The same for a resolver on a subnet that a bridge of this Mac's numbers too, as the
    /// one internet sharing or a virtual machine's network makes: 192.168.2.1 is the address
    /// internet sharing gives its bridge.
    func testAResolverAtAnAddressAnotherInterfaceHoldsNamesAFlowByDNS() {
        let resolver = IPAddress(bytes: [192, 168, 2, 1])
        XCTAssertEqual(eventsAfterAReply(from: resolver, to: Self.me, elsewhere: [resolver]), Self.namedByDNS)
    }

    /// A tunnel's frames carry no hardware address, so the IP source alone tells direction,
    /// and there only the tunnel's own addresses are this Mac's, as they are to the kernel
    /// filter: a packet under the LAN address did not leave through the tunnel.
    func testOnATunnelOnlyTheTunnelsAddressesAreThisMacs() {
        let tunnel = IPAddress(bytes: [10, 8, 0, 2])
        let hello = SnifferParserTests.clientHello(sni: Array("tunnel.example".utf8))
        let initial = SnifferParserTests.sealInitial([0x06, 0x00, 0x40 | UInt8(hello.count >> 8), UInt8(hello.count & 0xff)] + hello)
        func datagram(from source: IPAddress, port: UInt16) -> [UInt8] {
            let length = 8 + initial.count, total = 20 + length
            return [2, 0, 0, 0, 0x45, 0, UInt8(total >> 8), UInt8(total & 0xff), 0, 0, 0, 0, 64, 17, 0, 0] + source.bytes + Self.remote.bytes
                + [UInt8(port >> 8), UInt8(port & 0xff), 0x01, 0xbb, UInt8(length >> 8), UInt8(length & 0xff), 0, 0] + initial
        }
        let capture = Fed(linkType: PacketCapture.linkNull)
        let events = OSAllocatedUnfairLock<[FlowEvent]>(initialState: [])
        let sniffer = Sniffer(open: { _ in capture },
                              host: Sniffer.Host(primaryInterface: { "utun4" }, hardwareAddress: { _ in nil },
                                                 addresses: { _ in [tunnel] }, resolvers: { [] }),
                              onEvents: { new in events.withLock { $0 += new.undated } }, onStatus: { _ in })
        defer { sniffer.stop() }
        sniffer.start()
        // From port 53 the kernel filter passes the first as a DNS reply.
        capture.feed([datagram(from: Self.me, port: 53), datagram(from: tunnel, port: 50000)])
        XCTAssertTrue(eventually { events.withLock { $0 }.count >= 2 })
        let key = FlowKey(proto: .udp, localPort: 50000, remote: Self.remote, remotePort: 443)
        XCTAssertEqual(events.withLock { $0 }, [FlowEvent(key: key, kind: .opened, start: 0), FlowEvent(key: key, kind: .named("tunnel.example", .quic), start: 0)])
    }

    private static let me = IPAddress(bytes: [192, 168, 1, 5])
    private static let remote = IPAddress(bytes: [203, 0, 113, 7])

    /// An Ethernet frame from `source` carrying this Mac's SYN to `remote`, under `address`.
    private static func syn(from source: [UInt8], to destination: [UInt8] = [2, 0, 0, 0, 0, 9], address: IPAddress = me, port: UInt16) -> [UInt8] {
        destination + source + [0x08, 0x00, 0x45, 0, 0, 40, 0, 0, 0, 0, 64, 6, 0, 0] + address.bytes + remote.bytes
            + [UInt8(port >> 8), UInt8(port & 0xff), 0x01, 0xbb, 0, 0, 0, 1, 0, 0, 0, 0, 0x50, 0x02, 0xff, 0xff, 0, 0, 0, 0]
    }

    private static func opened(_ port: UInt16) -> FlowEvent {
        FlowEvent(key: FlowKey(proto: .tcp, localPort: port, remote: remote, remotePort: 443), kind: .opened, start: 0)
    }

    /// A sniffer on an Ethernet capture the test feeds, with no kernel filter in front, whose
    /// interface is checked only as often as given. Returns the openings it reports.
    private func ethernetSniffer(_ capture: Fed, mac: OSAllocatedUnfairLock<[UInt8]>, interfaceCheckEvery: TimeInterval) -> (Sniffer, OSAllocatedUnfairLock<[FlowEvent]>) {
        let events = OSAllocatedUnfairLock<[FlowEvent]>(initialState: [])
        let sniffer = Sniffer(open: { _ in capture },
                              host: Sniffer.Host(primaryInterface: { "en0" }, hardwareAddress: { _ in mac.withLock { $0 } }, gatewayHardwareAddresses: { _ in [] },
                                                 addresses: { _ in [Self.me] }, resolvers: { [] }, interfaceCheckEvery: interfaceCheckEvery),
                              onEvents: { new in events.withLock { $0 += new.undated.filter { $0.kind == .opened } } }, onStatus: { _ in })
        return (sniffer, events)
    }

    private static let first: [UInt8] = [0x2a, 0, 0, 0, 0, 1], rotated: [UInt8] = [0x2a, 0, 0, 0, 0, 2], other: [UInt8] = [0x00, 0x11, 0x22, 0x33, 0x44, 0x55]

    /// On Ethernet the namer is told the interface's hardware address, so a frame another host
    /// sent under this Mac's IP address opens no flow, with or without a kernel filter in
    /// front, before the address changes and after.
    func testOnEthernetOnlyFramesFromTheInterfaceOpenFlows() {
        let mac = OSAllocatedUnfairLock(initialState: Self.first)
        let capture = Fed(linkType: PacketCapture.linkEthernet)
        let (sniffer, events) = ethernetSniffer(capture, mac: mac, interfaceCheckEvery: 0.05)
        defer { sniffer.stop() }
        sniffer.start()
        capture.feed([Self.syn(from: Self.other, port: 50001), Self.syn(from: Self.first, port: 50002)])
        XCTAssertTrue(eventually { !events.withLock { $0 }.isEmpty })
        XCTAssertEqual(events.withLock { $0 }, [Self.opened(50002)], "the other host's frame opened nothing")

        // Frames from the new address are fed until the run has noticed it and one opens a flow.
        mac.withLock { $0 = Self.rotated }
        var port: UInt16 = 50100
        let deadline = Date().addingTimeInterval(10)
        while events.withLock({ $0 }).count < 2, Date() < deadline {
            port += 1
            capture.feed([Self.syn(from: Self.rotated, port: port)])
            usleep(50_000)
        }
        // Frames are read in the order fed, so once the second of these has opened its flow the
        // first has been read too.
        capture.feed([Self.syn(from: Self.first, port: 50003), Self.syn(from: Self.rotated, port: 50004)])
        XCTAssertTrue(eventually { events.withLock { $0 }.contains(Self.opened(50004)) }, "the namer follows the interface's new address")
        XCTAssertFalse(events.withLock { $0 }.contains(Self.opened(50003)), "and a frame from the old one opens nothing")
    }

    /// On a network whose gateway answers at a multicast hardware address, every frame this
    /// Mac sends past the link is addressed to one. The gateway's address is read when the
    /// capture opens and at each check of the interface; while it is a group address, frames
    /// to group addresses are read as sent, by the namer from its first packet and by the
    /// kernel filter, and when it is another host's address, or cannot be read, they are not.
    func testWhereTheGatewayAnswersAtAGroupAddressFramesToOneOpenFlows() {
        let cluster: [UInt8] = [0x01, 0x00, 0x5e, 0x7f, 0x00, 0x01], router: [UInt8] = [2, 0, 0, 0, 0, 9]
        let gateways = OSAllocatedUnfairLock<[[UInt8]]>(initialState: [cluster])
        func host() -> Sniffer.Host {
            Sniffer.Host(primaryInterface: { "en0" }, hardwareAddress: { _ in Self.first }, gatewayHardwareAddresses: { _ in gateways.withLock { $0 } },
                         addresses: { _ in [Self.me] }, resolvers: { [] }, interfaceCheckEvery: 0.05)
        }
        let capture = Fed(linkType: PacketCapture.linkEthernet)
        let events = OSAllocatedUnfairLock<[FlowEvent]>(initialState: [])
        let sniffer = Sniffer(open: { _ in capture }, host: host(),
                              onEvents: { new in events.withLock { $0 += new.undated.filter { $0.kind == .opened } } }, onStatus: { _ in })
        defer { sniffer.stop() }
        sniffer.start()
        capture.feed([Self.syn(from: Self.first, to: cluster, port: 50001)])
        XCTAssertTrue(eventually { events.withLock { $0 } == [Self.opened(50001)] }, "read as sent from the first packet")

        /// Feeds a frame to the group address and then one to a host's, some checks of the
        /// interface after the reading changed: frames are read in order, so once the second
        /// has opened its flow the first has been read.
        func opensAfterTheNextChecks(_ group: UInt16, _ unicast: UInt16) -> [FlowEvent] {
            usleep(300_000)
            capture.feed([Self.syn(from: Self.first, to: cluster, port: group), Self.syn(from: Self.first, to: router, port: unicast)])
            XCTAssertTrue(eventually { events.withLock { $0 }.contains(Self.opened(unicast)) })
            return events.withLock { $0 }.filter { $0 == Self.opened(group) || $0 == Self.opened(unicast) }
        }
        gateways.withLock { $0 = [router] }
        XCTAssertEqual(opensAfterTheNextChecks(50002, 50003), [Self.opened(50003)], "the gateway now answers at a host's address: a frame to a group address is not this Mac's")
        gateways.withLock { $0 = [router, cluster] }
        XCTAssertEqual(opensAfterTheNextChecks(50004, 50005), [Self.opened(50004), Self.opened(50005)], "one of two gateways at a group address is enough")
        gateways.withLock { $0 = [] }
        XCTAssertEqual(opensAfterTheNextChecks(50006, 50007), [Self.opened(50007)], "no gateway address to read: the test stays")

        // The kernel filter is built from the same reading, and rebuilt when it changes.
        gateways.withLock { $0 = [cluster] }
        let filtered = FakeCapture(linkType: PacketCapture.linkEthernet)
        let second = Sniffer(open: { _ in filtered }, host: host(), onEvents: { _ in }, onStatus: { _ in })
        defer { second.stop() }
        second.start()
        XCTAssertTrue(eventually { filtered.installed.count == 1 })
        XCTAssertEqual(filtered.installed.last, CaptureFilter.program(linkType: PacketCapture.linkEthernet, direction: .hardwareAddress(Self.first, gatewayAtGroupAddress: true)))
        gateways.withLock { $0 = [] }
        XCTAssertTrue(eventually { filtered.installed.count == 2 }, "rebuilt when the gateway's address can no longer be read")
        XCTAssertEqual(filtered.installed.last, CaptureFilter.program(linkType: PacketCapture.linkEthernet, direction: .hardwareAddress(Self.first)))
        XCTAssertNotEqual(filtered.installed.first, filtered.installed.last, "and the two programs differ")
    }

    /// The interface's hardware address is read every second, and can change in between.
    /// With no kernel filter in front, the first frame sent from the new address has the
    /// address read again and is read as sent.
    func testTheFirstFrameFromANewHardwareAddressOpensItsFlow() {
        let mac = OSAllocatedUnfairLock(initialState: Self.first)
        let capture = Fed(linkType: PacketCapture.linkEthernet)
        let (sniffer, events) = ethernetSniffer(capture, mac: mac, interfaceCheckEvery: 60)
        defer { sniffer.stop() }
        sniffer.start()
        capture.feed([Self.syn(from: Self.first, port: 50002)])
        XCTAssertTrue(eventually { events.withLock { $0 } == [Self.opened(50002)] })

        mac.withLock { $0 = Self.rotated }
        capture.feed([Self.syn(from: Self.rotated, port: 50004)])
        XCTAssertTrue(eventually { events.withLock { $0 }.count >= 2 })
        XCTAssertEqual(events.withLock { $0 }, [Self.opened(50002), Self.opened(50004)])
    }

    /// With the kernel filter in front, a frame sent from a new hardware address is dropped
    /// before anything reads it, so no packet can prompt the reading that would follow the
    /// address. The address is read every second, whatever arrives, and the filter rebuilt.
    func testBehindTheKernelFilterANewHardwareAddressIsFollowedWithinSeconds() {
        let mac = OSAllocatedUnfairLock(initialState: Self.first)
        let capture = Fed(linkType: PacketCapture.linkEthernet, filtering: true)
        let (sniffer, events) = ethernetSniffer(capture, mac: mac, interfaceCheckEvery: 60)
        defer { sniffer.stop() }
        sniffer.start()
        // Fed until the filter is in and one opens a flow: a frame fed before is not filtered.
        var port: UInt16 = 50000
        while events.withLock({ $0 }).isEmpty, port < 50040 {
            port += 1
            capture.feed([Self.syn(from: Self.first, port: port)])
            usleep(50_000)
        }
        capture.feed([Self.syn(from: Self.other, port: 50050), Self.syn(from: Self.first, port: 50051)])
        XCTAssertTrue(eventually { events.withLock { $0 }.contains(Self.opened(50051)) })
        XCTAssertFalse(events.withLock { $0 }.contains(Self.opened(50050)), "the filter is in front: another host's frame is not copied")

        mac.withLock { $0 = Self.rotated }
        let before = events.withLock { $0 }.count
        port = 50100
        let deadline = Date().addingTimeInterval(3)
        while events.withLock({ $0 }).count == before, Date() < deadline {
            port += 1
            capture.feed([Self.syn(from: Self.rotated, port: port)])
            usleep(50_000)
        }
        XCTAssertGreaterThan(events.withLock { $0 }.count, before, "a frame sent from the new address opened its flow, with the interface's next check a minute away")
    }

    /// A reading of a tunnel can lack one of its addresses for a moment. The namer keeps
    /// such an address, and so does the kernel filter, which is built from the namer's
    /// addresses: built from the one reading, it dropped what this Mac sent from the address.
    func testATunnelsFilterKeepsAnAddressOneReadingLacks() throws {
        let v4 = IPAddress(bytes: [10, 8, 0, 2]), v6 = IPAddress(bytes: [0xfd, 0] + [UInt8](repeating: 0, count: 13) + [2])
        // How many of the next readings find the tunnel without its IPv4 address, and how
        // many have been made since.
        let readings = OSAllocatedUnfairLock<(lacking: Int, since: Int)>(initialState: (0, 0))
        let tunnel = FakeCapture(linkType: PacketCapture.linkNull)
        let vpn = Sniffer(open: { _ in tunnel },
                          host: Sniffer.Host(primaryInterface: { "utun4" }, hardwareAddress: { _ in nil },
                                             addresses: { _ in
                                                 readings.withLock { r in
                                                     r.since += 1
                                                     guard r.lacking > 0 else { return [v4, v6] }
                                                     r.lacking -= 1
                                                     return [v6]
                                                 }
                                             }, interfaceCheckEvery: 0.05),
                          onEvents: { _ in }, onStatus: { _ in })
        defer { vpn.stop() }
        vpn.start()
        XCTAssertTrue(eventually { tunnel.installed.count == 1 })
        readings.withLock { $0 = (2, 0) }
        XCTAssertTrue(eventually { readings.withLock { $0.since } >= 8 }, "the two readings without the address were made, and others after them")
        let syn: [UInt8] = [2, 0, 0, 0, 0x45, 0, 0, 40, 0, 0, 0, 0, 64, 6, 0, 0] + v4.bytes + Self.remote.bytes
            + [0xc3, 0x50, 0x01, 0xbb, 0, 0, 0, 1, 0, 0, 0, 0, 0x50, 0x02, 0xff, 0xff, 0, 0, 0, 0]
        for (number, filter) in tunnel.installed.enumerated() {
            XCTAssertEqual(CaptureFilterTests.Interpreter.run(filter, on: syn), CaptureFilter.snapLength, "filter \(number + 1) passes a SYN from the address")
        }
        XCTAssertEqual(tunnel.installed.count, 1, "and none was built without it")
    }

    /// On a network this Mac has just joined, its first lookup can leave before the sniffer
    /// has read the new address and the new resolver. The query is then a packet between two
    /// addresses it does not know, which has both read again, and the reply names the
    /// connection that follows. So the kernel filter copies the port-53 traffic of any
    /// server: built for the resolvers read before, it would drop that query and its reply.
    func testTheFirstLookupOnANewNetworkNamesItsConnection() {
        let joined = IPAddress(bytes: [172, 20, 10, 2]), itsResolver = IPAddress(bytes: [9, 9, 9, 9])
        let network = OSAllocatedUnfairLock(initialState: (address: Self.me, resolver: IPAddress(bytes: [192, 168, 1, 1])))
        let capture = Fed(linkType: PacketCapture.linkEthernet, filtering: true)
        let events = OSAllocatedUnfairLock<[FlowEvent]>(initialState: [])
        // The interface is not checked while the test runs: only a packet has it read again.
        let sniffer = Sniffer(open: { _ in capture },
                              host: Sniffer.Host(primaryInterface: { "en0" }, hardwareAddress: { _ in Self.first }, gatewayHardwareAddresses: { _ in [] },
                                                 addresses: { _ in [network.withLock { $0.address }] }, resolvers: { [network.withLock { $0.resolver }] },
                                                 interfaceCheckEvery: 3600, addressCheckEvery: 3600),
                              onEvents: { new in events.withLock { $0 += new } }, onStatus: { _ in })
        defer { sniffer.stop() }
        sniffer.start()
        // Fed until the filter is in and one opens a flow: a frame fed before is not filtered.
        var port: UInt16 = 50000
        while events.withLock({ $0 }).isEmpty, port < 50040 {
            port += 1
            capture.feed([Self.syn(from: Self.first, port: port)])
            usleep(50_000)
        }
        XCTAssertFalse(events.withLock { $0 }.isEmpty)
        // A packet has the addresses read again once a second at most, counted from the capture's start.
        usleep(1_100_000)

        network.withLock { $0 = (joined, itsResolver) }
        capture.feed([Self.query(from: joined, to: itsResolver), Self.reply(from: itsResolver, to: joined)])
        // Opened long enough ago for the DNS fallback to be due at the next pass.
        capture.feed([Self.syn(from: Self.first, address: joined, port: 50060)], secondsAgo: FlowNamer.dnsFallbackAfter + 1)
        XCTAssertTrue(eventually { events.withLock { $0 }.contains { $0.kind == .named("cdn.example.net", .dns) } })
    }

    /// An opener that does not return until the test lets it, as a broker request that is slow
    /// to answer. Counts how many opens have begun.
    private final class SlowOpen: @unchecked Sendable {
        private let gate = DispatchSemaphore(value: 0)
        private let begun = OSAllocatedUnfairLock(initialState: 0)
        var opens: Int { begun.withLock { $0 } }
        func open() throws -> any CaptureSource {
            let number = begun.withLock { n -> Int in n += 1; return n }
            if number == 1 { _ = gate.wait(timeout: .now() + 20) }
            return FakeCapture(linkType: PacketCapture.linkEthernet)
        }
        func release() { gate.signal() }
    }

    /// A restart while the run is inside open() (the broker request can take its full timeout)
    /// must not block the caller, must not start a second run beside the first, and the old
    /// run must say nothing once it has been stopped.
    func testRestartDuringOpenNeitherBlocksNorOverlaps() {
        let statuses = OSAllocatedUnfairLock<[Sniffer.Status]>(initialState: [])
        let slow = SlowOpen()
        let sniffer = Sniffer(open: { _ in try slow.open() },
                              host: Sniffer.Host(primaryInterface: { "en0" }, hardwareAddress: { _ in [2, 0, 0, 0, 0, 1] }, gatewayHardwareAddresses: { _ in [] }, addresses: { _ in [] }),
                              onEvents: { _ in }, onStatus: { status in statuses.withLock { $0.append(status) } })
        defer { slow.release(); sniffer.stop() }
        sniffer.start()
        XCTAssertTrue(eventually { slow.opens == 1 }, "the first run is inside open")

        let began = Date()
        sniffer.stop()
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.5, "stop returns without waiting for the run: it is the main actor's call")
        sniffer.start()
        usleep(500_000)
        XCTAssertEqual(slow.opens, 1, "the second run waits for the first to end before it opens a device")

        slow.release()
        XCTAssertTrue(eventually { statuses.withLock { $0 }.count >= 2 })
        XCTAssertEqual(statuses.withLock { $0 }, [.stopped, .capturing(interface: "en0")],
                       "the stopped run reports only that it stopped, and before the new run reports")
    }
}

private extension Array where Element == FlowEvent {
    /// The events with every flow started at zero: the packets these tests feed carry the
    /// clock's time, which an expected event cannot repeat.
    var undated: [FlowEvent] { map { FlowEvent(key: $0.key, kind: $0.kind, start: 0) } }
}
