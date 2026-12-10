//
//  WiFiDiscoveryTests.swift
//  DSPi ConsoleTests
//
//  Device discovery on the network.  Nothing here reaches the LAN: rounds use
//  a capturing socket, Bonjour is fed by hand, and the one real socket talks
//  to a responder on 127.0.0.1.
//

import XCTest
import Network
import Combine
import Darwin
@testable import DSPi_Console

@MainActor
final class WiFiDiscoveryTests: XCTestCase {

    /// Records sends and lets a test deliver replies.
    final class CapturingSocket: WiFiDiscoverSocket {
        var sent: [(Data, WiFiAddress)] = []
        var handler: ((Data, String) -> Void)?
        var closed = false
        func startReceiving(_ handler: @escaping (Data, String) -> Void) { self.handler = handler }
        func send(_ datagram: Data, to destination: WiFiAddress) { sent.append((datagram, destination)) }
        func close() { closed = true }
    }

    nonisolated static let serial = "0123456789ABCDEF"
    nonisolated static let mac = "02:00:00:00:00:01"

    private func ip(_ s: String) -> UInt32 { WiFiBroadcast.parseIPv4(s)! }

    private func record(_ name: String, flags: Int32, addr: String, mask: String?, bcast: String? = nil) -> WiFiInterfaceRecord {
        WiFiInterfaceRecord(name: name, flags: UInt32(flags), address: ip(addr),
                            netmask: mask.map(ip), broadcast: bcast.map(ip))
    }

    private func discoverReply(length: Int = 64, serial: String? = WiFiDiscoveryTests.serial,
                               macLast: UInt8 = 1, port: UInt16 = WiFiTuning.defaultPort) -> Data {
        var p = [UInt8](WiFiWireTests.discoverPayload(length: length, serial: serial.map { Array($0.utf8) }, port: port))
        p[13] = macLast
        return WiFiWireTests.discoverReply(Data(p))
    }

    private func discoverAdvert(host: String, serial: String? = WiFiDiscoveryTests.serial, macLast: UInt8 = 1) -> WiFiAdvert {
        WiFiWire.parseDiscoverReply(discoverReply(length: serial == nil ? 48 : 64, serial: serial, macLast: macLast),
                                    host: host)!
    }

    private func bonjourAdvert(instance: String = "DSPi-0001", host: String, serial: String?) -> WiFiAdvert {
        var txt = ["txtvers": "1", "wire": "1", "vc": "1", "plat": "rp2350", "fw": "1.1.7-beta3"]
        if let serial = serial { txt["sn"] = serial }
        return WiFiWire.parseBonjour(instance: instance, host: host, port: WiFiTuning.defaultPort, txt: txt)!
    }

    // MARK: - Directed broadcasts

    let broadcastFlags = IFF_UP | IFF_BROADCAST | IFF_RUNNING

    func testComputedBroadcastForA24() {
        let r = record("en0", flags: broadcastFlags, addr: "192.0.2.10", mask: "255.255.255.0")
        XCTAssertEqual(WiFiBroadcast.directedBroadcasts([r]), ["192.0.2.255"])
    }

    func testKernelBroadcastPreferred() {
        let r = record("en0", flags: broadcastFlags, addr: "192.0.2.10", mask: "255.255.255.0", bcast: "192.0.2.127")
        XCTAssertEqual(WiFiBroadcast.directedBroadcasts([r]), ["192.0.2.127"])
    }

    func testSkippedInterfaces() {
        let records = [
            record("lo0", flags: IFF_UP | IFF_LOOPBACK, addr: "127.0.0.1", mask: "255.0.0.0"),
            record("utun3", flags: IFF_UP | IFF_POINTOPOINT, addr: "198.51.100.2", mask: "255.255.255.0",
                   bcast: "198.51.100.1"),
            record("en1", flags: IFF_BROADCAST, addr: "203.0.113.5", mask: "255.255.255.0"),
            record("en2", flags: broadcastFlags, addr: "203.0.113.9", mask: "255.255.255.254"),
            record("en3", flags: broadcastFlags, addr: "203.0.113.10", mask: "255.255.255.255"),
            record("en0", flags: broadcastFlags, addr: "192.0.2.10", mask: "255.255.255.0"),
        ]
        XCTAssertEqual(WiFiBroadcast.directedBroadcasts(records), ["192.0.2.255"])
    }

    func testSystemInterfacesReadWithoutCrashing() {
        // Only checks the getifaddrs wrapper; loopback must never yield a broadcast.
        let records = WiFiBroadcast.systemInterfaces()
        XCTAssertFalse(WiFiBroadcast.directedBroadcasts(records).contains("127.255.255.255"))
    }

    // MARK: - DISCOVER round

    func testRoundSendsToLimitedAndDirectedBroadcasts() {
        let sock = CapturingSocket()
        let dests = WiFiDiscoverRound.destinations(
            directedBroadcasts: ["192.0.2.255", "198.51.100.255"],
            known: [WiFiAddress(host: "192.0.2.10", port: 50000),
                    WiFiAddress(host: "192.0.2.255", port: WiFiTuning.defaultPort)])
        let round = WiFiDiscoverRound(socket: sock, destinations: dests, listen: 60, seq: 0x5150) { _ in }
        round.start()
        XCTAssertEqual(sock.sent.map(\.1), [
            WiFiAddress(host: "255.255.255.255", port: WiFiTuning.defaultPort),
            WiFiAddress(host: "192.0.2.255", port: WiFiTuning.defaultPort),
            WiFiAddress(host: "198.51.100.255", port: WiFiTuning.defaultPort),
            WiFiAddress(host: "192.0.2.10", port: 50000),
        ])
        let expected = WiFiWire.Request(type: .discover, seq: 0x5150, token: Data()).encode()
        XCTAssertTrue(sock.sent.allSatisfy { $0.0 == expected })
        round.cancel()
        XCTAssertTrue(sock.closed)
    }

    func testRoundDeduplicatesBySourceIP() {
        let sock = CapturingSocket()
        var result: [WiFiAdvert]?
        let round = WiFiDiscoverRound(socket: sock, destinations: [], listen: 60, seq: 1) { result = $0 }
        round.start()
        round.receive(discoverReply(), from: "192.0.2.10")
        round.receive(discoverReply(), from: "192.0.2.10")
        round.receive(Data([0xA5, 0x00]), from: "192.0.2.11")
        round.receive(discoverReply(serial: nil, macLast: 2), from: "192.0.2.12")
        round.finish()
        XCTAssertEqual(result?.map(\.host), ["192.0.2.10", "192.0.2.12"])
        XCTAssertTrue(sock.closed)
        round.receive(discoverReply(), from: "192.0.2.13")
        XCTAssertEqual(result?.count, 2)
    }

    func testRoundRepliesThroughTheSocketHandler() {
        let sock = CapturingSocket()
        let done = expectation(description: "round")
        let round = WiFiDiscoverRound(socket: sock, destinations: [], listen: 0.2, seq: 1) { replies in
            XCTAssertEqual(replies.map(\.serial), [Self.serial])
            done.fulfill()
        }
        round.start()
        sock.handler?(discoverReply(), "192.0.2.10")
        wait(for: [done], timeout: 5)
    }

    // MARK: - Merging

    func testDiscoverAndBonjourWithSerialMerge() {
        let t = Date(timeIntervalSince1970: 1000)
        let devices = WiFiDiscoveryMerger.merge([
            WiFiSighting(advert: discoverAdvert(host: "192.0.2.10"), lastSeen: t),
            WiFiSighting(advert: bonjourAdvert(host: "192.0.2.10", serial: Self.serial), lastSeen: t),
        ])
        XCTAssertEqual(devices.count, 1)
        let d = devices[0]
        XCTAssertEqual(d.id, "sn:\(Self.serial)")
        XCTAssertEqual(d.mac, Self.mac)
        XCTAssertEqual(d.name, "DSPi-Test")
        XCTAssertEqual(d.bonjourInstance, "DSPi-0001")
        XCTAssertEqual(d.sources, [.discover, .bonjour])
    }

    func testBonjourWithoutSerialJoinsByHost() {
        let t = Date(timeIntervalSince1970: 1000)
        let devices = WiFiDiscoveryMerger.merge([
            WiFiSighting(advert: discoverAdvert(host: "192.0.2.10", serial: nil), lastSeen: t),
            WiFiSighting(advert: bonjourAdvert(host: "192.0.2.10", serial: nil), lastSeen: t.addingTimeInterval(1)),
        ])
        XCTAssertEqual(devices.count, 1)
        XCTAssertEqual(devices[0].id, "mac:\(Self.mac)")
        XCTAssertNil(devices[0].serial)
        XCTAssertEqual(devices[0].firmware, FirmwareVersion(1, 1, 7, 3))
        XCTAssertEqual(devices[0].lastSeen, t.addingTimeInterval(1))
        XCTAssertEqual(devices[0].sources, [.discover, .bonjour])
    }

    func testBonjourWithoutSerialOnOtherHostStaysApart() {
        let t = Date(timeIntervalSince1970: 1000)
        let devices = WiFiDiscoveryMerger.merge([
            WiFiSighting(advert: discoverAdvert(host: "192.0.2.10", serial: nil), lastSeen: t),
            WiFiSighting(advert: bonjourAdvert(host: "192.0.2.11", serial: nil), lastSeen: t),
        ])
        XCTAssertEqual(devices.count, 2)
    }

    func testTwoDevicesStayDistinct() {
        let t = Date(timeIntervalSince1970: 1000)
        let devices = WiFiDiscoveryMerger.merge([
            WiFiSighting(advert: discoverAdvert(host: "192.0.2.10", serial: nil, macLast: 1), lastSeen: t),
            WiFiSighting(advert: discoverAdvert(host: "192.0.2.11", serial: nil, macLast: 2), lastSeen: t),
        ])
        XCTAssertEqual(Set(devices.map(\.id)), ["mac:02:00:00:00:00:01", "mac:02:00:00:00:00:02"])
    }

    func testSerialWinsOverMacAsKey() {
        // Same serial, different MACs (a radio module swap) is one device;
        // the freshest address is the one to use.
        let t = Date(timeIntervalSince1970: 1000)
        let devices = WiFiDiscoveryMerger.merge([
            WiFiSighting(advert: discoverAdvert(host: "192.0.2.10", macLast: 1), lastSeen: t),
            WiFiSighting(advert: discoverAdvert(host: "192.0.2.11", macLast: 2), lastSeen: t.addingTimeInterval(2)),
        ])
        XCTAssertEqual(devices.count, 1)
        XCTAssertEqual(devices[0].id, "sn:\(Self.serial)")
        XCTAssertEqual(devices[0].host, "192.0.2.11")
        XCTAssertEqual(devices[0].mac, "02:00:00:00:00:02")
    }

    // MARK: - Expiry and withdrawal

    func testDiscoverSightingExpiresAfterMissedRounds() {
        var table = WiFiSightingTable()
        table.maxMissedRounds = 2
        let t = Date(timeIntervalSince1970: 1000)
        table.applyRound([discoverAdvert(host: "192.0.2.10")], at: t)
        XCTAssertEqual(table.devices.count, 1)
        table.applyRound([], at: t.addingTimeInterval(5))
        XCTAssertEqual(table.devices.count, 1)
        table.applyRound([], at: t.addingTimeInterval(10))
        XCTAssertEqual(table.devices.count, 0)
    }

    func testDiscoverSightingExpiresByAge() {
        var table = WiFiSightingTable()
        table.maxMissedRounds = 100
        table.maxAge = 20
        let t = Date(timeIntervalSince1970: 1000)
        table.applyRound([discoverAdvert(host: "192.0.2.10")], at: t)
        table.expire(now: t.addingTimeInterval(19))
        XCTAssertEqual(table.devices.count, 1)
        table.expire(now: t.addingTimeInterval(21))
        XCTAssertEqual(table.devices.count, 0)
    }

    func testReplyResetsMissedRounds() {
        var table = WiFiSightingTable()
        table.maxMissedRounds = 2
        let t = Date(timeIntervalSince1970: 1000)
        table.applyRound([discoverAdvert(host: "192.0.2.10")], at: t)
        table.applyRound([], at: t.addingTimeInterval(5))
        table.applyRound([discoverAdvert(host: "192.0.2.10")], at: t.addingTimeInterval(10))
        table.applyRound([], at: t.addingTimeInterval(15))
        XCTAssertEqual(table.devices.count, 1)
    }

    func testBonjourWithdrawal() {
        let resolver: WiFiBonjourBrowser.Resolver = { _, completion in
            completion(("192.0.2.10", Int(WiFiTuning.defaultPort)))
            return AnyCancellable {}
        }
        let browser = WiFiBonjourBrowser(resolver: resolver)
        browser.usesSystemBrowser = false
        let disco = WiFiDiscovery(socketFactory: { CapturingSocket() }, interfaces: { [] },
                                  bonjour: { browser }, roundInterval: 3600)
        disco.listenTime = 3600
        disco.start()
        let endpoint = NWEndpoint.service(name: "DSPi-0001", type: WiFiTuning.bonjourServiceType,
                                          domain: "local.", interface: nil)
        let txt = ["txtvers": "1", "wire": "1", "vc": "1", "plat": "rp2040", "fw": "1.1.7", "sn": Self.serial]
        browser.ingest([(name: "DSPi-0001", txt: txt, endpoint: endpoint)])

        let listed = expectation(description: "listed")
        let sub = disco.$devices.sink { if $0.count == 1 { listed.fulfill() } }
        wait(for: [listed], timeout: 5)
        XCTAssertEqual(disco.devices.first?.id, "sn:\(Self.serial)")
        XCTAssertEqual(disco.devices.first?.sources, [.bonjour])
        XCTAssertEqual(disco.devices.first?.host, "192.0.2.10")

        browser.ingest([])
        XCTAssertEqual(disco.devices, [])
        sub.cancel()
        disco.stop()
    }

    func testCoordinatorPublishesRoundResultsAndStops() {
        let sock = CapturingSocket()
        let disco = WiFiDiscovery(socketFactory: { sock },
                                  interfaces: { [self.record("en0", flags: self.broadcastFlags,
                                                             addr: "192.0.2.10", mask: "255.255.255.0")] },
                                  bonjour: { nil }, roundInterval: 3600)
        disco.listenTime = 0.2
        disco.start()
        XCTAssertEqual(sock.sent.map(\.1.host), ["255.255.255.255", "192.0.2.255"])
        sock.handler?(discoverReply(), "192.0.2.20")
        let published = expectation(description: "published")
        published.assertForOverFulfill = false   // published again when the round ends
        let sub = disco.$devices.sink { if $0.count == 1 { published.fulfill() } }
        wait(for: [published], timeout: 5)   // listed as the reply arrives
        let deadline = Date().addingTimeInterval(5)
        while disco.roundsCompleted == 0, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(disco.roundsCompleted, 1)
        XCTAssertEqual(disco.devices.first?.host, "192.0.2.20", "still listed after the round ends")
        sub.cancel()
        disco.stop()
        XCTAssertEqual(disco.devices, [])
    }

    // MARK: - Loopback

    /// A real socket against a responder on 127.0.0.1 answering a unicast
    /// DISCOVER with a canned 64-byte reply.
    func testLoopbackResponder() throws {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) }
        }, 0)
        XCTAssertEqual(withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }, 0)
        let port = UInt16(bigEndian: addr.sin_port)
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let reply = discoverReply()
        let responder = Thread {
            var buf = [UInt8](repeating: 0, count: 2048)
            var from = sockaddr_in()
            var flen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &flen) }
            }
            guard n >= WiFiWire.requestHeaderSize, buf[0] == 0xA5, buf[1] == 0x10 else { return }
            _ = reply.withUnsafeBytes { b in
                withUnsafePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, b.baseAddress, b.count, 0, $0, flen) }
                }
            }
        }
        responder.start()

        let sock = try XCTUnwrap(WiFiUDPSocket.make())
        let done = expectation(description: "round")
        var got: [WiFiAdvert] = []
        let round = WiFiDiscoverRound(socket: sock, destinations: [WiFiAddress(host: "127.0.0.1", port: port)],
                                      listen: 1.0, seq: 9) { got = $0; done.fulfill() }
        round.start()
        wait(for: [done], timeout: 5)
        XCTAssertEqual(got.count, 1)
        XCTAssertEqual(got.first?.host, "127.0.0.1")
        XCTAssertEqual(got.first?.serial, Self.serial)
        XCTAssertEqual(got.first?.port, WiFiTuning.defaultPort)
    }

    // MARK: - Pace

    func testAReplyIsListedBeforeTheListenEnds() {
        let sock = CapturingSocket()
        let disco = WiFiDiscovery(socketFactory: { sock }, interfaces: { [] }, bonjour: { nil }, roundInterval: 3600)
        disco.listenTime = 3600
        disco.start()
        defer { disco.stop() }
        sock.handler?(discoverReply(), "192.0.2.10")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(disco.devices.map(\.serial), [Self.serial])
        XCTAssertEqual(disco.roundsCompleted, 0, "listed while the round still listens")
    }

    func testFastRoundsShortenTheIntervalAndListenThenRestoreThem() {
        let disco = WiFiDiscovery(socketFactory: { CapturingSocket() }, interfaces: { [] }, bonjour: { nil },
                                  roundInterval: 5)
        disco.setFastRounds(true)
        XCTAssertEqual(disco.roundInterval, WiFiDiscovery.idleRoundInterval)
        XCTAssertLessThan(disco.listenTime, disco.roundInterval)
        disco.setFastRounds(false)
        XCTAssertEqual(disco.roundInterval, 5)
        XCTAssertEqual(disco.listenTime, WiFiTuning.discoverListen)
    }

    func testFastRoundsKeepRunningWhenTheListenOverlapsTheInterval() {
        let disco = WiFiDiscovery(socketFactory: { CapturingSocket() }, interfaces: { [] }, bonjour: { nil },
                                  roundInterval: 0.1)
        disco.listenTime = 0.15   // longer than the interval
        disco.start()
        defer { disco.stop() }
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        XCTAssertGreaterThanOrEqual(disco.roundsCompleted, 3, "a busy round hands on to the next")
    }

    func testMissedRoundsDoNotExpireABoardBeforeTheMinimumAge() {
        var table = WiFiSightingTable()
        let t = Date(timeIntervalSince1970: 1000)
        table.applyRound([discoverAdvert(host: "192.0.2.10")], at: t)
        for i in 1...4 { table.applyRound([], at: t.addingTimeInterval(Double(i))) }
        XCTAssertEqual(table.devices.count, 1, "four 1 s rounds missed, still inside the minimum age")
        table.applyRound([], at: t.addingTimeInterval(11))
        XCTAssertEqual(table.devices.count, 0)
    }

    func testANewBonjourAdvertIsReported() {
        var table = WiFiSightingTable()
        let t = Date(timeIntervalSince1970: 1000)
        let a = bonjourAdvert(host: "192.0.2.10", serial: Self.serial)
        XCTAssertTrue(table.setBonjour([a], at: t))
        XCTAssertFalse(table.setBonjour([a], at: t.addingTimeInterval(1)), "unchanged")
    }
}
