//
//  WiFiTelemetryTests.swift
//  DSPi ConsoleTests
//
//  Telemetry push (firmware current_architecture.md "Telemetry push"): the
//  datagram decode and sequence rules, then subscription, routing and
//  fallback against WiFiFakeDevice on 127.0.0.1.
//

import XCTest
@testable import DSPi_Console

// MARK: - Wire

final class WiFiTelemetryWireTests: XCTestCase {
    private func push(seq: UInt16 = 7, time: UInt32 = 0x0102_0304, part: UInt8 = 0, of count: UInt8 = 1,
                      epoch: UInt8 = 9, _ sections: [(UInt8, [UInt8])]) -> WiFiWire.Telemetry {
        WiFiWire.Telemetry(seq: seq, deviceTimeUs: time, part: part, partCount: count, epoch: epoch,
                           sections: sections.map { .init(id: $0.0, payload: Data($0.1)) })
    }

    func testHeaderLayoutAndRoundTrip() throws {
        let t = push(seq: 0x1234, part: 1, of: 2, epoch: 0xFE, [(1, [1, 2, 3]), (9, []), (2, [3, 5])])
        let d = t.encode()
        XCTAssertEqual(Array(d.prefix(13)), [0xA5, 0x42, 0x34, 0x12, 14, 0, 0x04, 0x03, 0x02, 0x01, 1, 2, 0xFE])
        XCTAssertEqual(Array(d[13..<19]), [1, 3, 0, 1, 2, 3])
        XCTAssertEqual(d.count, 13 + 14)
        XCTAssertEqual(WiFiWire.decode(d), .telemetry(t))
    }

    func testMalformedDatagramsAreRejectedWhole() {
        let good = [UInt8](push([(1, [1, 2, 3]), (3, [4])]).encode())
        XCTAssertNotNil(WiFiWire.Telemetry.decode(good))
        var longer = good; longer[4] &+= 1
        XCTAssertNil(WiFiWire.decode(Data(longer)), "body length beyond the datagram")
        XCTAssertNil(WiFiWire.decode(Data(good + [0])), "a trailing byte the length does not cover")
        var overrun = good; overrun[14] = 9
        XCTAssertNil(WiFiWire.decode(Data(overrun)), "a section running past the body")
        var badPart = good; badPart[10] = 1
        XCTAssertNil(WiFiWire.decode(Data(badPart)), "part 1 of 1")
        var three = good; three[11] = 3
        XCTAssertNil(WiFiWire.decode(Data(three)), "a third part never exists")
        var zero = good; zero[11] = 0
        XCTAssertNil(WiFiWire.decode(Data(zero)))
        XCTAssertNil(WiFiWire.decode(Data(good.prefix(12))), "a 12-byte header (the first format) is short")
        // A section header cut short.
        var cut = [UInt8](push([]).encode()); cut += [1, 0]; cut[4] = 2
        XCTAssertNil(WiFiWire.decode(Data(cut)))
        XCTAssertEqual(WiFiWire.decode(push([]).encode()), .telemetry(push([])), "an empty part is valid")
    }

    func testAPushIsNeverAReply() {
        guard case .telemetry? = WiFiWire.decode(push([(1, [0])]).encode()) else { return XCTFail() }
    }

    func testSubscribePayload() {
        let s = WiFiTelemetry.Subscription(intervalMs: 60, sectionMask: 0x018E, rtaChannelMask: 0x0003,
                                           slowMask: 0x0188, slowDivider: 4)
        XCTAssertEqual(Array(s.encode()), [60, 0, 0x8E, 0x01, 3, 0, 0x88, 0x01, 4, 0])
        XCTAssertEqual(Array(WiFiTelemetry.Subscription.off.encode()), Array(repeating: 0, count: 10))
    }

    func testSequencer() {
        var s = WiFiTelemetry.Sequencer()
        XCTAssertTrue(s.accept(seq: 10))
        XCTAssertFalse(s.accept(seq: 10), "duplicate")
        XCTAssertFalse(s.accept(seq: 9), "late")
        XCTAssertTrue(s.accept(seq: 11))
        XCTAssertTrue(s.accept(seq: 30000), "a forward jump within half the space")
        XCTAssertTrue(s.accept(seq: 60000))
        XCTAssertTrue(s.accept(seq: 65535))
        XCTAssertTrue(s.accept(seq: 0), "wrap")
        XCTAssertFalse(s.accept(seq: 65535), "from before the wrap")
        XCTAssertFalse(s.restarted(deviceNext: 1))
        XCTAssertFalse(s.restarted(deviceNext: 0), "a push sent after the GET may already be taken")
        XCTAssertTrue(s.restarted(deviceNext: 65000), "behind what was taken: the device restarted")
        XCTAssertFalse(WiFiTelemetry.Sequencer().restarted(deviceNext: 0))
    }
}

// MARK: - Against the fake device

final class WiFiTelemetryTests: XCTestCase {
    private var fakes: [WiFiFakeDevice] = []
    private var links: [WiFiDeviceLink] = []
    private static let serial = "0123456789ABCDEF"

    override func tearDown() {
        links.forEach { $0.stop() }
        links.removeAll()
        fakes.forEach { $0.stop() }
        fakes.removeAll()
        super.tearDown()
    }

    private func tuning() -> UDPControlTuning {
        var t = UDPControlTuning()
        t.resendSchedule = Array(repeating: 0.05, count: 4)
        t.helloInterval = 60
        t.livenessCheckInterval = 0.05
        t.telemetryEvaluateInterval = 0.05
        t.telemetryKeepalive = 0.5
        t.telemetryStallAfter = 0.5
        t.telemetryRetryBackoff = [0.2, 0.4]
        return t
    }

    private func fake(supported: Bool = true) throws -> WiFiFakeDevice {
        let f = try WiFiFakeDevice(token: Data(repeating: 0x5A, count: 8))
        f.telemetrySupported = supported
        fakes.append(f)
        return f
    }

    private func link(_ f: WiFiFakeDevice, id: UInt8 = 1, name: String = "Studio Mac",
                      tuning t: UDPControlTuning? = nil) -> WiFiDeviceLink {
        let l = WiFiDeviceLink(serial: Self.serial, host: "127.0.0.1", port: f.port, token: f.token,
                               identity: WiFiClientIdentity(clientID: Data([id, 1, 2, 3, 4, 5, 6, 7]), name: name),
                               tuning: t ?? tuning())
        links.append(l)
        return l
    }

    /// A reliable GET, which says HELLO first and so claims control.
    @discardableResult
    private func claim(_ l: WiFiDeviceLink) -> LinkStatus {
        let cmd = VC.SYS.PLATFORM
        return l.execute(LinkCmdRequest(tag: 1, handle: 0, direction: .get, bRequest: cmd.number,
                                        wIndex: cmd.usbIndex, wLength: 7)).status
    }

    private struct Read {
        var command: VendorCommand
        var value: UInt16 = 0
        var length: UInt16
    }

    private static let levels = Read(command: VC.MEAS.LEVELS, length: 39)
    private static func bands(_ ch: UInt16) -> Read { Read(command: VC.MEAS.RTA_BANDS, value: ch, length: 82) }
    private static let rtaStatus = Read(command: VC.MEAS.RTA_STATUS, length: 24)
    private static let system = Read(command: VC.SYS.SYSTEM_STATUS, length: 16)

    private func poll(_ l: WiFiDeviceLink, _ r: Read) -> LinkCmdResponse {
        l.executePoll(LinkCmdRequest(tag: 1, handle: 0, direction: .get, bRequest: r.command.number,
                                     wValue: r.value, wIndex: r.command.usbIndex, wLength: r.length))
    }

    /// The view model's meter timer: every read once per 60 ms tick.
    private func drive(_ l: WiFiDeviceLink, _ reads: [Read], for seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            reads.forEach { _ = poll(l, $0) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.06))
        }
    }

    /// Drive until `cond`, false on timeout.
    private func drive(_ l: WiFiDeviceLink, _ reads: [Read], until timeout: TimeInterval,
                       _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            reads.forEach { _ = poll(l, $0) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.06))
        }
        return cond()
    }

    private func waitUntil(_ timeout: TimeInterval = 2, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return cond()
    }

    private func subscription(_ f: WiFiFakeDevice) -> WiFiTelemetry.Subscription? {
        guard let p = f.telemetrySubscription.map({ [UInt8]($0) }) else { return nil }
        func u16(_ i: Int) -> UInt16 { UInt16(p[i]) | UInt16(p[i + 1]) << 8 }
        return .init(intervalMs: u16(0), sectionMask: u16(2), rtaChannelMask: u16(4), slowMask: u16(6), slowDivider: p[8])
    }

    private func telemetrySetsSent(_ f: WiFiFakeDevice) -> Int {
        f.received.filter { $0.request.type == .set && $0.command == VC.RADIO.TELEMETRY }.count
    }

    // MARK: Subscription

    func testSubscribesOnClaimWithWhatTheDisplayReads() throws {
        let f = try fake()
        let l = link(f)
        XCTAssertEqual(claim(l), .ok)
        let reads = [Self.levels, Self.bands(0), Self.bands(1), Self.rtaStatus]
        XCTAssertTrue(drive(l, reads, until: 3) { l.telemetry.isFlowing })
        let sub = try XCTUnwrap(subscription(f))
        XCTAssertEqual(sub, .init(intervalMs: 60, sectionMask: 1 << 1 | 1 << 2 | 1 << 3, rtaChannelMask: 0b11,
                                  slowMask: 1 << 3, slowDivider: 4))
        XCTAssertEqual(f.received.first?.request.type, .hello, "control is claimed before anything else")
        XCTAssertEqual(f.gets(of: VC.SYS.PAGE_COMMANDS, value: UInt16(VC.RADIO.TELEMETRY.page)), 1,
                       "the board's own command list is read once")
    }

    func testRtaChannelChangeAndAnalyserOffUpdateTheSubscription() throws {
        let f = try fake()
        let l = link(f)
        claim(l)
        XCTAssertTrue(drive(l, [Self.levels, Self.bands(0)], until: 3) { subscription(f)?.rtaChannelMask == 0b1 })
        XCTAssertTrue(drive(l, [Self.levels, Self.bands(3)], until: 4) { subscription(f)?.rtaChannelMask == 0b1000 },
                      "the old channel drops out once it is no longer read")
        XCTAssertTrue(drive(l, [Self.levels], until: 4) { subscription(f)?.sectionMask == 1 << 1 },
                      "analyser off: section 2 leaves the subscription")
        XCTAssertTrue(waitUntil(4) { f.telemetrySubscription == nil }, "nothing read: unsubscribed")
        XCTAssertEqual(f.telemetrySets.last.map { Array($0.prefix(2)) }, [0, 0])
    }

    func testIdleAnalyserIsArmedByAPolledReadAsBefore() throws {
        let f = try fake()
        let l = link(f)
        claim(l)
        let reads = [Self.levels, Self.bands(0), Self.rtaStatus]
        XCTAssertTrue(drive(l, reads, until: 3) { l.telemetry.isFlowing && f.analyserRunning })
        drive(l, reads, for: 0.4)
        let gets = f.gets(of: VC.MEAS.RTA_BANDS)
        drive(l, reads, for: 0.5)
        XCTAssertEqual(f.gets(of: VC.MEAS.RTA_BANDS), gets, "bands come from pushes while it runs")
        // It goes idle (auto-off, another host) while this view still watches:
        // pushes stop carrying bands, and the next band read is a GET that arms it.
        f.analyserRunning = false
        XCTAssertTrue(drive(l, reads, until: 1) { f.gets(of: VC.MEAS.RTA_BANDS) > gets },
                      "polled within a slow refresh, not after the 1 s stall")
        XCTAssertTrue(f.analyserRunning)
        XCTAssertTrue(drive(l, reads, until: 1) { l.telemetry.isFlowing })
    }

    func testStoppedAnalyserStaysStoppedWhenTheViewLetsGo() throws {
        let f = try fake()
        let l = link(f)
        claim(l)
        XCTAssertTrue(drive(l, [Self.levels, Self.bands(0), Self.rtaStatus], until: 3) {
            l.telemetry.isFlowing && f.analyserRunning
        })
        // The view goes away: band reads stop, then RTA_STOP, as SpectrumAnalyser.release does.
        let stop = VC.MEAS.RTA_STOP
        XCTAssertEqual(l.execute(LinkCmdRequest(tag: 1, handle: 0, direction: .set, bRequest: stop.number,
                                                wIndex: stop.usbIndex)).status, .ok)
        let gets = f.gets(of: VC.MEAS.RTA_BANDS)
        XCTAssertTrue(drive(l, [Self.levels], until: 4) { subscription(f)?.sectionMask == 1 << 1 },
                      "section 2 leaves once nothing reads it")
        XCTAssertFalse(f.analyserRunning, "pushes sent with section 2 still subscribed never armed it")
        XCTAssertEqual(f.gets(of: VC.MEAS.RTA_BANDS), gets)
    }

    // MARK: Routing

    func testPushedSectionsEqualThePolledReplies() throws {
        let f = try fake()
        // Fixed replies, so a push and a poll of the same moment can be compared.
        let fixed: [WiFiTelemetry.Key: Data] = [
            .init(command: VC.MEAS.LEVELS, value: 0): Data((0..<39).map { UInt8($0 * 5 & 0xFF) }),
            .init(command: VC.MEAS.RTA_BANDS, value: 2): {
                var b = [UInt8](repeating: 0x33, count: 82); b[0] = RTA_CFG_VERSION; b[1] = 2; b[3] = 10; b[4] = 7; b[5] = 0
                return Data(b)
            }(),
            .init(command: VC.MEAS.RTA_STATUS, value: 0): Data(repeating: 0x11, count: 24),
            .init(command: VC.DYN.LIMITER_METERS, value: 0): Data((0..<16).map { UInt8($0) }),
            .init(command: VC.FX.SUBHARM_METER, value: 0): Data((0..<16).map { UInt8(200 - $0) }),
            .init(command: VC.FX.UPMIX_STATUS, value: 0): Data((0..<32).map { UInt8($0 ^ 0x5A) }),
            .init(command: VC.SYS.SYSTEM_STATUS, value: 0): Data([0, 0x2D, 0x31, 0x01, 0x80, 0xBB, 0, 0] + Array(repeating: 9, count: 8)),
            .init(command: VC.MEAS.SIGGEN_STATUS, value: 0): Data([2, 0, 0x10, 0x27, 0, 0, 3, 0] + Array(repeating: 0, count: 8)),
        ]
        f.getHandler = { cmd, value, _ in fixed[.init(command: cmd, value: value)].map { (0, $0) } }
        let reads = fixed.keys.map { key in
            Read(command: key.command, value: key.value, length: UInt16(fixed[key]!.count))
        }
        let l = link(f)
        claim(l)
        var polled: [WiFiTelemetry.Key: Data] = [:]
        for r in reads {
            let resp = poll(l, r)
            if resp.status == .ok { polled[.init(command: r.command, value: r.value)] = resp.payload }
        }
        XCTAssertTrue(drive(l, reads, until: 3) { l.telemetry.isFlowing })
        drive(l, reads, for: 0.4)
        let before = displayGets(f).count
        let served = l.telemetry.stats.served
        for r in reads {
            let key = WiFiTelemetry.Key(command: r.command, value: r.value)
            let resp = poll(l, r)
            XCTAssertEqual(resp.status, .ok, "\(key)")
            XCTAssertEqual(resp.payload, fixed[key], "\(key): the section is the GET reply")
            if let p = polled[key] { XCTAssertEqual(resp.payload, p, "\(key): same bytes as the poll") }
        }
        XCTAssertEqual(displayGets(f).count, before, "all eight came from the push")
        XCTAssertEqual(l.telemetry.stats.served - served, reads.count)

        // Through the transport the view model uses, to the decoders.
        let transport = WiFiDeviceTransport(link: l)
        let frame = try XCTUnwrap(transport.pollData(VC.MEAS.RTA_BANDS, value: 2, length: 82))
        XCTAssertEqual(RtaBandFrame.fromData(frame), RtaBandFrame.fromData(fixed[.init(command: VC.MEAS.RTA_BANDS, value: 2)]!))
        let st = try XCTUnwrap(transport.pollData(VC.MEAS.SIGGEN_STATUS, length: 16))
        XCTAssertEqual(SiggenStatus.fromData(st), SiggenStatus.fromData(fixed[.init(command: VC.MEAS.SIGGEN_STATUS, value: 0)]!))
        XCTAssertEqual(transport.pollData(VC.MEAS.LEVELS, length: 20), fixed[.init(command: VC.MEAS.LEVELS, value: 0)]!.prefix(20),
                       "a shorter read gets the prefix, as the GET would")
    }

    func testTwoPartRefreshServesEverySection() throws {
        let f = try fake()
        f.telemetryMaxBody = 200   // levels and channel 0 in part 0, channel 1 and status in part 1
        let l = link(f)
        claim(l)
        let reads = [Self.levels, Self.bands(0), Self.bands(1), Self.rtaStatus]
        XCTAssertTrue(drive(l, reads, until: 3) { l.telemetry.isFlowing })
        drive(l, reads, for: 0.4)
        let gets = displayGets(f).count
        let sent = f.telemetrySent
        drive(l, reads, for: 1.0)
        XCTAssertEqual(displayGets(f).count, gets, "nothing polled")
        XCTAssertGreaterThan(f.telemetrySent - sent, 20, "two datagrams per 60 ms refresh")
        XCTAssertEqual(l.telemetry.stats.stale, 0, "part 1 follows part 0 and is not taken for a late datagram")
    }

    func testMissingPart1FallsBackOnlyForItsSections() throws {
        let f = try fake()
        f.telemetryMaxBody = 200
        f.telemetryDropPart1 = true
        let l = link(f)
        claim(l)
        let reads = [Self.levels, Self.bands(0), Self.bands(1)]
        XCTAssertTrue(drive(l, reads, until: 3) { l.telemetry.isFlowing })
        drive(l, reads, for: 0.6)
        let levels = f.gets(of: VC.MEAS.LEVELS), ch0 = f.gets(of: VC.MEAS.RTA_BANDS, value: 0)
        let ch1 = f.gets(of: VC.MEAS.RTA_BANDS, value: 1)
        drive(l, reads, for: 1.0)
        XCTAssertEqual(f.gets(of: VC.MEAS.LEVELS), levels)
        XCTAssertEqual(f.gets(of: VC.MEAS.RTA_BANDS, value: 0), ch0)
        XCTAssertGreaterThan(f.gets(of: VC.MEAS.RTA_BANDS, value: 1) - ch1, 8, "part 1's channel is polled")
        XCTAssertEqual(poll(l, Self.bands(1)).status, .ok)
    }

    // MARK: Ordering

    private func levelsPush(seq: UInt16, time: UInt32, epoch: UInt8, fill: UInt8) -> WiFiWire.Telemetry {
        WiFiWire.Telemetry(seq: seq, deviceTimeUs: time, part: 0, partCount: 1, epoch: epoch,
                           sections: [.init(id: 1, payload: Data(repeating: fill, count: 39))])
    }

    /// GETs from the display; the epoch read after each subscribing SET is the link's own.
    private func displayGets(_ f: WiFiFakeDevice) -> [WiFiFakeDevice.Received] {
        f.received.filter { $0.request.type == .get && $0.command != VC.RADIO.TELEMETRY }
    }

    private func seen(_ l: WiFiDeviceLink) -> Int {
        let s = l.telemetry.stats
        return s.pushes + s.stale + s.otherEpoch
    }

    /// Inject one push and wait until the link has taken or dropped it.
    private func inject(_ f: WiFiFakeDevice, _ l: WiFiDeviceLink, _ t: WiFiWire.Telemetry) {
        let before = seen(l)
        XCTAssertTrue(f.sendTelemetry(t))
        XCTAssertTrue(waitUntil(1) { seen(l) > before })
    }

    private func knownEpoch(_ l: WiFiDeviceLink) -> UInt8? {
        if case .known(let e) = l.telemetry.epoch { return e }
        return nil
    }

    private func pausedAndFlowing() throws -> (WiFiFakeDevice, WiFiDeviceLink) {
        let f = try fake()
        var t = tuning()
        t.telemetryStallAfter = 3
        let l = link(f, tuning: t)
        claim(l)
        XCTAssertTrue(drive(l, [Self.levels], until: 3) { l.telemetry.isFlowing })
        f.telemetryPaused = true
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        return (f, l)
    }

    func testOutOfOrderAndDuplicateDatagramsAreDropped() throws {
        let (f, l) = try pausedAndFlowing()
        let e = try XCTUnwrap(knownEpoch(l))
        let t0 = f.deviceTimeUs &+ 1_000
        inject(f, l, levelsPush(seq: 300, time: t0, epoch: e, fill: 0xA1))
        XCTAssertEqual(poll(l, Self.levels).payload, Data(repeating: 0xA1, count: 39))
        let stale = l.telemetry.stats.stale
        inject(f, l, levelsPush(seq: 299, time: t0 &+ 60_000, epoch: e, fill: 0xB2))
        inject(f, l, levelsPush(seq: 300, time: t0 &+ 90_000, epoch: e, fill: 0xC3))
        XCTAssertEqual(l.telemetry.stats.stale - stale, 2, "device time plays no part: both carry a later clock")
        XCTAssertEqual(poll(l, Self.levels).payload, Data(repeating: 0xA1, count: 39), "late and duplicate ignored")
        let other = l.telemetry.stats.otherEpoch
        inject(f, l, levelsPush(seq: 400, time: t0 &+ 100_000, epoch: e &- 1, fill: 0xEE))
        XCTAssertEqual(l.telemetry.stats.otherEpoch - other, 1, "a late datagram of the previous subscription")
        XCTAssertEqual(poll(l, Self.levels).payload, Data(repeating: 0xA1, count: 39))
        inject(f, l, levelsPush(seq: 301, time: t0 &+ 120_000, epoch: e, fill: 0xD4))
        XCTAssertEqual(poll(l, Self.levels).payload, Data(repeating: 0xD4, count: 39))
    }

    func testSequenceWrapIsInOrder() throws {
        let (f, l) = try pausedAndFlowing()
        let e = try XCTUnwrap(knownEpoch(l))
        let t0 = f.deviceTimeUs &+ 1_000
        var fill: UInt8 = 1
        // Forward in steps under half the space, through the wrap.
        for (i, seq) in [UInt16(20000), 40000, 60000, 65534, 65535, 0, 1].enumerated() {
            fill = UInt8(0x40 + i)
            inject(f, l, levelsPush(seq: seq, time: t0 &+ UInt32(i) * 60_000, epoch: e, fill: fill))
            XCTAssertEqual(poll(l, Self.levels).payload, Data(repeating: fill, count: 39), "seq \(seq)")
        }
        let stale = l.telemetry.stats.stale
        inject(f, l, levelsPush(seq: 65535, time: t0 &+ 900_000, epoch: e, fill: 0x7F))
        XCTAssertEqual(l.telemetry.stats.stale - stale, 1, "a datagram from before the wrap is late")
        XCTAssertEqual(poll(l, Self.levels).payload, Data(repeating: fill, count: 39))
    }

    func testEpochWrapAndALateDatagramOfThePreviousEpoch() throws {
        let f = try fake()
        f.telemetryEpoch = 254
        let a = link(f, id: 1, name: "Studio Mac")
        claim(a)
        XCTAssertTrue(drive(a, [Self.levels], until: 3) { a.telemetry.isFlowing })
        XCTAssertEqual(knownEpoch(a), 255)
        // A takeover ends it; taking back subscribes again under the wrapped epoch.
        var off = tuning(); off.telemetryEnabled = false
        let b = link(f, id: 2, name: "Kitchen Mac", tuning: off)
        b.takeControl()
        XCTAssertEqual(claim(b), .ok)
        XCTAssertTrue(waitUntil { a.accessProblem != nil })
        a.takeControl()
        XCTAssertEqual(claim(a), .ok)
        XCTAssertTrue(drive(a, [Self.levels], until: 3) { a.telemetry.isFlowing && knownEpoch(a) == 0 })
        f.telemetryPaused = true
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        let held = poll(a, Self.levels).payload
        let other = a.telemetry.stats.otherEpoch
        // Epoch 255 is 'before' 0 only by the wrap; it is dropped because it is not ours.
        inject(f, a, levelsPush(seq: 60000, time: f.deviceTimeUs &+ 1_000, epoch: 255, fill: 0x99))
        XCTAssertEqual(a.telemetry.stats.otherEpoch - other, 1)
        XCTAssertEqual(poll(a, Self.levels).payload, held)
    }

    func testNewSubscriptionAfterASilentRebootUnderTheSameEpochValue() throws {
        let f = try fake()
        var t = tuning()
        t.telemetryStallAfter = 3   // recovery must come from the anchors, not the stall
        let l = link(f, tuning: t)
        claim(l)
        XCTAssertTrue(drive(l, [Self.levels], until: 3) { l.telemetry.isFlowing })
        drive(l, [Self.levels], for: 0.5)   // the sequence moves well past 0
        XCTAssertEqual(knownEpoch(l), 1)
        let stalls = l.telemetry.stats.stalls
        // Reboot: no holder, epoch back to 0.  The keepalive SET claims and
        // subscribes again, epoch 1 once more, with the sequence back at 0.
        f.reboot()
        let pushes = l.telemetry.stats.pushes
        XCTAssertTrue(drive(l, [Self.levels], until: 2) { l.telemetry.stats.pushes > pushes + 5 },
                      "the GET after the keepalive shows the restart")
        XCTAssertEqual(knownEpoch(l), 1)
        XCTAssertEqual(l.telemetry.stats.stalls, stalls)
        XCTAssertGreaterThanOrEqual(l.telemetry.stats.epochCorrections, 1)
    }

    func testNewSubscriptionAfterASilentRebootUnderAnotherEpoch() throws {
        let f = try fake()
        f.telemetryEpoch = 40
        var t = tuning()
        t.telemetryStallAfter = 3
        let l = link(f, tuning: t)
        claim(l)
        XCTAssertTrue(drive(l, [Self.levels], until: 3) { l.telemetry.isFlowing })
        XCTAssertEqual(knownEpoch(l), 41)
        f.reboot()   // the new subscription is epoch 1, 'older' than 41 by any u8 order
        let pushes = l.telemetry.stats.pushes
        XCTAssertTrue(drive(l, [Self.levels], until: 2) { l.telemetry.stats.pushes > pushes + 5 })
        XCTAssertEqual(knownEpoch(l), 1)
    }

    // MARK: Polls and fallback

    func testDisplayPollsAreSuppressedWhilePushesFlow() throws {
        let f = try fake()
        let l = link(f)
        claim(l)
        let reads = [Self.levels, Self.bands(0), Self.system]
        XCTAssertTrue(drive(l, reads, until: 3) { l.telemetry.isFlowing })
        drive(l, reads, for: 0.4)
        let gets = displayGets(f).count
        let served = l.telemetry.stats.served
        // A read the push does not carry still goes to the device.
        let bins = Read(command: VC.MEAS.RTA_BINS, length: 64)
        drive(l, reads + [bins], for: 1.0)
        let newGets = displayGets(f).dropFirst(gets)
        XCTAssertTrue(newGets.allSatisfy { $0.command == VC.MEAS.RTA_BINS }, "only uncovered reads polled")
        XCTAssertGreaterThan(newGets.count, 8)
        XCTAssertGreaterThan(l.telemetry.stats.served - served, 3 * 10)
    }

    func testFallsBackToPollingWhenPushesStopAndRecovers() throws {
        let f = try fake()
        let l = link(f)
        claim(l)
        XCTAssertTrue(drive(l, [Self.levels], until: 3) { l.telemetry.isFlowing })
        drive(l, [Self.levels], for: 0.3)
        let polled = f.gets(of: VC.MEAS.LEVELS)
        let sets = telemetrySetsSent(f)
        f.telemetryPaused = true
        XCTAssertTrue(drive(l, [Self.levels], until: 2) { f.gets(of: VC.MEAS.LEVELS) > polled + 3 },
                      "polling resumes within the stall window")
        XCTAssertEqual(poll(l, Self.levels).status, .ok, "meters keep updating meanwhile")
        XCTAssertGreaterThanOrEqual(l.telemetry.stats.stalls, 1)
        XCTAssertTrue(drive(l, [Self.levels], until: 2) { telemetrySetsSent(f) > sets }, "it subscribes again")
        f.telemetryPaused = false
        XCTAssertTrue(drive(l, [Self.levels], until: 3) { l.telemetry.isFlowing })
        drive(l, [Self.levels], for: 0.3)
        let again = f.gets(of: VC.MEAS.LEVELS)
        drive(l, [Self.levels], for: 0.6)
        XCTAssertEqual(f.gets(of: VC.MEAS.LEVELS), again, "back on pushes")
    }

    func testRetriesWithBackoffWhileTheDeviceRefuses() throws {
        let f = try fake()
        let l = link(f)
        claim(l)
        f.forceStatus(LinkStatus.vcBusy.rawValue, count: 3) { $0.command == VC.RADIO.TELEMETRY }
        XCTAssertTrue(drive(l, [Self.levels], until: 4) { l.telemetry.isFlowing })
        XCTAssertEqual(l.telemetry.stats.failures, 3)
        XCTAssertEqual(telemetrySetsSent(f), 4, "spaced by the backoff, not one per tick")
    }

    // MARK: Lifetime

    func testResubscribesAfterTakeoverAndTakingBack() throws {
        let f = try fake()
        let a = link(f, id: 1, name: "Studio Mac")
        claim(a)
        XCTAssertTrue(drive(a, [Self.levels], until: 3) { a.telemetry.isFlowing })
        let b = link(f, id: 2, name: "Kitchen Mac")
        b.takeControl()
        XCTAssertEqual(claim(b), .ok)
        XCTAssertNil(f.telemetrySubscription, "a holder change ends it")
        XCTAssertTrue(waitUntil { a.accessProblem == .controlTaken(by: "Kitchen Mac") })
        XCTAssertFalse(a.telemetry.isFlowing)
        a.takeControl()
        XCTAssertEqual(claim(a), .ok)
        XCTAssertTrue(drive(a, [Self.levels], until: 3) { a.telemetry.isFlowing && f.telemetrySubscription != nil })
        XCTAssertEqual(f.holderName, "Studio Mac")
    }

    func testResubscribesAfterTheDeviceForgetsUs() throws {
        let f = try fake()
        let l = link(f)
        claim(l)
        XCTAssertTrue(drive(l, [Self.levels], until: 3) { l.telemetry.isFlowing })
        let subs = l.telemetry.stats.subscribes
        f.reboot()   // also a radio restart or a lapse: no holder, no subscription
        XCTAssertTrue(drive(l, [Self.levels], until: 4) {
            f.telemetrySubscription != nil && l.telemetry.isFlowing && l.telemetry.stats.subscribes > subs
        })
    }

    func testRestartOnANewSocketResubscribes() throws {
        let f = try fake()
        let l = link(f)
        claim(l)
        XCTAssertTrue(drive(l, [Self.levels], until: 3) { l.telemetry.isFlowing })
        let port = f.holderPort
        // The engine restarts on a fresh socket: BYE, then HELLO from a new port.
        l.reset(token: f.token)
        XCTAssertEqual(claim(l), .ok)
        XCTAssertNotEqual(f.holderPort, port)
        XCTAssertTrue(drive(l, [Self.levels], until: 3) { l.telemetry.isFlowing && f.telemetrySubscription != nil })
    }

    // MARK: Old firmware

    func testDeviceWithoutTheCommandKeepsPolling() throws {
        let f = try fake(supported: false)
        let l = link(f)
        claim(l)
        drive(l, [Self.levels, Self.bands(0)], for: 1.2)
        XCTAssertEqual(telemetrySetsSent(f), 0, "the board's command list says no: nothing is tried")
        XCTAssertEqual(f.gets(of: VC.SYS.PAGE_COMMANDS, value: UInt16(VC.RADIO.TELEMETRY.page)), 1)
        XCTAssertGreaterThan(f.gets(of: VC.MEAS.LEVELS), 12)
        XCTAssertFalse(l.telemetry.isFlowing)
        XCTAssertEqual(poll(l, Self.levels).status, .ok)
    }

    func testRefusedSubscribeIsNotRetried() throws {
        let f = try fake(supported: false)
        // The command list claims it, but the SET is refused as unknown.
        let page = UInt16(VC.RADIO.TELEMETRY.page)
        f.getHandler = { cmd, value, _ in
            guard cmd == VC.SYS.PAGE_COMMANDS, value == page else { return nil }
            return (0, Data(repeating: 0xFF, count: 64))
        }
        let l = link(f)
        claim(l)
        drive(l, [Self.levels], for: 1.2)
        XCTAssertEqual(telemetrySetsSent(f), 1)
        XCTAssertGreaterThan(f.gets(of: VC.MEAS.LEVELS), 12)
        XCTAssertFalse(l.telemetry.isFlowing)
    }

    func testTelemetryOffInTuningPollsAsBefore() throws {
        let f = try fake()
        var t = tuning()
        t.telemetryEnabled = false
        let l = link(f, tuning: t)
        claim(l)
        drive(l, [Self.levels], for: 0.8)
        XCTAssertEqual(telemetrySetsSent(f), 0)
        XCTAssertEqual(f.gets(of: VC.SYS.PAGE_COMMANDS), 0)
    }

    // MARK: Liveness

    func testPushesKeepTheLinkOnline() throws {
        let f = try fake()
        var t = tuning()
        t.degradedAfter = 0.4
        t.offlineAfter = 5
        t.telemetryKeepalive = 30   // no SET keepalive: only pushes arrive
        let l = link(f, tuning: t)
        claim(l)
        XCTAssertTrue(drive(l, [Self.levels], until: 3) { l.telemetry.isFlowing })
        drive(l, [Self.levels], for: 0.8)
        XCTAssertEqual(l.liveness, .online, "no replies for 0.8 s, but pushes")
        f.telemetryPaused = true
        f.silent = true
        XCTAssertTrue(waitUntil(2) { l.liveness == .degraded })
    }
}
