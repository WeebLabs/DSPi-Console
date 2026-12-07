//
//  WiFiDeliveryTests.swift
//  DSPi ConsoleTests
//
//  Delivery classes over Wi-Fi (Documentation/wifi_device_support_plan.md,
//  "Delivery classes and timing"): disposable display polls beside reliable
//  requests, against WiFiFakeDevice on 127.0.0.1 with seeded loss and delay.
//

import XCTest
import Combine
@testable import DSPi_Console

final class WiFiDeliveryTests: XCTestCase {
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

    private func fast() -> UDPControlTuning {
        var t = UDPControlTuning()
        t.resendSchedule = [0.05, 0.1, 0.2, 0.4]
        t.pollDeadline = 0.1
        t.helloInterval = 60
        t.livenessCheckInterval = 0.05
        t.busyRetryDelay = 0.01
        return t
    }

    private func setup(tuning: UDPControlTuning? = nil, identity: WiFiClientIdentity? = nil,
                       token: Data = WiFiFakeDevice.randomToken()) throws -> (WiFiFakeDevice, WiFiDeviceLink) {
        let f = try WiFiFakeDevice(token: token)
        fakes.append(f)
        let l = WiFiDeviceLink(serial: Self.serial, host: "127.0.0.1", port: f.port, token: token,
                               identity: identity, tuning: tuning ?? fast())
        links.append(l)
        return (f, l)
    }

    private func get(_ cmd: VendorCommand, value: UInt16 = 0, length: Int = 16) -> LinkCmdRequest {
        LinkCmdRequest(tag: 1, handle: 0, direction: .get, bRequest: cmd.number, wValue: value,
                       wIndex: cmd.usbIndex, wLength: UInt16(length))
    }

    private func set(_ cmd: VendorCommand, value: UInt16 = 0, _ payload: Data) -> LinkCmdRequest {
        LinkCmdRequest(tag: 2, handle: 0, direction: .set, bRequest: cmd.number, wValue: value,
                       wIndex: cmd.usbIndex, payload: payload)
    }

    private func waitUntil(_ timeout: TimeInterval = 3, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return cond()
    }

    // MARK: The disposable lane

    func testPollIsSentOnceAndDroppedAtItsDeadline() throws {
        let (f, l) = try setup()
        f.dropReply { $0.command == VC.MEAS.LEVELS }
        let t0 = Date()
        let r = l.executePoll(get(VC.MEAS.LEVELS))
        let took = Date().timeIntervalSince(t0)
        XCTAssertEqual(r.status, .timeout)
        XCTAssertEqual(f.received.filter { $0.command == VC.MEAS.LEVELS }.count, 1, "never resent")
        XCTAssertLessThan(took, fast().pollDeadline + 0.1)
        XCTAssertEqual(l.engine.pollsDropped, 1)
        // The next poll goes out on its own seq and is answered.
        XCTAssertEqual(l.executePoll(get(VC.MEAS.LEVELS)).status, .ok)
    }

    func testOnlyPlainGetsAreDisposable() throws {
        let (f, l) = try setup()
        // A SET handed to the poll path still runs reliably: its lost reply is resent.
        f.dropReply { $0.request.type == .set }
        XCTAssertEqual(l.executePoll(set(VC.ROUTE.MASTER_VOLUME, Data([0, 0, 0, 0]))).status, .ok)
        XCTAssertEqual(f.received.filter { $0.request.type == .set }.count, 2)
        // Wired-only and USB-only commands are refused before anything is sent.
        let before = f.requestCount
        XCTAssertEqual(l.executePoll(get(VC.MEAS.RTA_BANDS_ALL, length: 64)).status, .vcBlocked)
        XCTAssertEqual(f.requestCount, before)
    }

    func testLateReplyIsNeverTakenForALaterPoll() throws {
        let (f, l) = try setup()
        var served: UInt8 = 0
        let lock = NSLock()
        f.getHandler = { cmd, _, _ in
            guard cmd == VC.MEAS.LEVELS else { return nil }
            lock.lock(); defer { lock.unlock() }
            served &+= 1
            return (0, Data([served]))
        }
        var first = true
        f.delayRule = { rx in
            guard rx.command == VC.MEAS.LEVELS else { return nil }
            defer { first = false }
            return first ? 0.25 : 0
        }
        XCTAssertEqual(l.executePoll(get(VC.MEAS.LEVELS)).status, .timeout)
        // The late reply (payload 1) lands while this poll (payload 2) is out.
        let second = l.executePoll(get(VC.MEAS.LEVELS))
        XCTAssertEqual(second.status, .ok)
        XCTAssertEqual(second.payload, Data([2]))
        XCTAssertTrue(waitUntil(1) { l.engine.staleReplies >= 1 }, "the late reply was seen and discarded")
        XCTAssertEqual(l.executePoll(get(VC.MEAS.LEVELS)).payload, Data([3]))
    }

    /// Both lanes busy under jitter, loss and spikes: every answer is the one
    /// for its own request (the payload echoes wValue).
    func testReorderedRepliesAreNeverMisattributed() throws {
        let (f, l) = try setup()
        f.getHandler = { _, wValue, _ in (0, Data([UInt8(wValue & 0xFF), UInt8(wValue >> 8)])) }
        f.conditions = .init(requestLoss: 0.05, replyLoss: 0.05, meanDelay: 0.03, jitter: 0.03,
                             spikeChance: 0.1, spikeDelay: 0.12, seed: 7)
        let group = DispatchGroup()
        let mismatches = Counter(), answered = Counter()
        for lane in 0..<3 {
            DispatchQueue.global().async(group: group) {
                for i in 0..<40 {
                    let value = UInt16(lane * 1000 + i)
                    let req = self.get(lane == 0 ? VC.SYS.PLATFORM : VC.MEAS.RTA_BANDS, value: value, length: 2)
                    let r = lane == 0 ? l.execute(req) : l.executePoll(req)
                    guard r.status == .ok else { continue }
                    answered.add()
                    if r.payload != Data([UInt8(value & 0xFF), UInt8(value >> 8)]) { mismatches.add() }
                }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 60), .success)
        XCTAssertEqual(mismatches.value, 0)
        XCTAssertGreaterThan(answered.value, 80)
        XCTAssertGreaterThan(f.lostReplies + f.lostRequests, 0, "the conditions did lose datagrams")
    }

    // MARK: No head-of-line blocking

    func testLostPollDoesNotDelayASet() throws {
        var t = fast()
        t.pollDeadline = 0.5
        let (f, l) = try setup(tuning: t)
        f.dropReply { $0.command == VC.MEAS.LEVELS }
        XCTAssertEqual(l.execute(get(VC.SYS.PLATFORM, length: 7)).status, .ok)
        let pollDone = expectation(description: "poll")
        DispatchQueue.global().async {
            _ = l.executePoll(self.get(VC.MEAS.LEVELS))
            pollDone.fulfill()
        }
        XCTAssertTrue(waitUntil(1) { f.received.contains { $0.command == VC.MEAS.LEVELS } })
        let t0 = Date()
        XCTAssertEqual(l.execute(set(VC.ROUTE.MASTER_VOLUME, Data([0, 0, 0, 0]))).status, .ok)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.2, "the SET did not wait for the lost poll")
        wait(for: [pollDone], timeout: 2)
    }

    func testPollsKeepFlowingWhileAReliableRequestResends() throws {
        let (f, l) = try setup()
        XCTAssertEqual(l.execute(get(VC.SYS.PLATFORM, length: 7)).status, .ok)
        // The SET's first three replies are lost: it spends 0.35 s resending.
        f.dropReply(count: 3) { $0.request.type == .set }
        let setDone = expectation(description: "set")
        var setStatus: LinkStatus?
        DispatchQueue.global().async {
            setStatus = l.execute(self.set(VC.ROUTE.MASTER_VOLUME, Data([0, 0, 0, 0]))).status
            setDone.fulfill()
        }
        XCTAssertTrue(waitUntil(1) { f.received.contains { $0.request.type == .set } })
        var polled = 0
        let t0 = Date()
        while Date().timeIntervalSince(t0) < 0.3 {
            if l.executePoll(get(VC.MEAS.LEVELS)).status == .ok { polled += 1 }
        }
        wait(for: [setDone], timeout: 3)
        XCTAssertEqual(setStatus, .ok)
        XCTAssertGreaterThan(polled, 5, "polls were answered during the SET's resends")
    }

    // MARK: SETs stay exactly once

    func testSetsRunExactlyOnceUnderLossWithPollsInterleaved() throws {
        let (f, l) = try setup()
        f.conditions = .init(requestLoss: 0.1, replyLoss: 0.2, meanDelay: 0.01, jitter: 0.01, seed: 11)
        let stop = Flag()
        let polls = DispatchGroup()
        DispatchQueue.global().async(group: polls) {
            while !stop.isSet { _ = l.executePoll(self.get(VC.MEAS.LEVELS)) }
        }
        var statuses: [LinkStatus] = []
        for i in 0..<40 {
            statuses.append(l.execute(set(VC.ROUTE.MASTER_VOLUME, Data([UInt8(i), 0, 0, 0]))).status)
        }
        stop.set()
        XCTAssertEqual(polls.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(statuses, Array(repeating: .ok, count: 40))
        let setSeqs = Set(f.received.filter { $0.request.type == .set }.map { $0.request.seq })
        XCTAssertEqual(setSeqs.count, 40)
        for seq in setSeqs { XCTAssertEqual(f.executions(seq: seq), 1, "seq \(seq) ran once") }
        XCTAssertGreaterThan(f.lostReplies, 0)
    }

    // MARK: Liveness

    func testDroppedPollsAloneNeverMarkTheDeviceOffline() throws {
        var t = fast()
        t.helloInterval = 0.2
        t.degradedAfter = 0.6
        t.offlineAfter = 1.2
        let (f, l) = try setup(tuning: t, identity: WiFiClientIdentity(clientID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
                                                                     name: "Test Mac"))
        l.start()
        l.wantsNotifications = true
        XCTAssertTrue(waitUntil(2) { l.liveness == .online })
        // Every poll is lost; the keepalive HELLO still gets through.
        f.dropReply(count: 10_000) { $0.command == VC.MEAS.LEVELS }
        var seen = Set<WiFiLiveness>()
        let t0 = Date()
        while Date().timeIntervalSince(t0) < 2.0 {
            _ = l.executePoll(get(VC.MEAS.LEVELS))
            seen.insert(l.liveness)
        }
        XCTAssertEqual(seen, [.online])
        XCTAssertGreaterThan(l.engine.pollsDropped, 10)
    }

    /// A device that is gone is offline after `offlineAfter`, polls or no polls.
    func testDeadDeviceGoesOfflineOnTheSameClock() throws {
        var t = fast()
        t.degradedAfter = 0.4
        t.offlineAfter = 0.8
        for polling in [false, true] {
            let (f, l) = try setup(tuning: t)
            XCTAssertEqual(l.execute(get(VC.SYS.PLATFORM, length: 7)).status, .ok)
            f.silent = true
            let t0 = Date()
            let stop = Flag()
            if polling {
                DispatchQueue.global().async { while !stop.isSet { _ = l.executePoll(self.get(VC.MEAS.LEVELS)) } }
            }
            XCTAssertTrue(waitUntil(3) { l.liveness == .offline })
            stop.set()
            let took = Date().timeIntervalSince(t0)
            XCTAssertGreaterThan(took, t.offlineAfter - 0.1, "polling: \(polling)")
            XCTAssertLessThan(took, t.offlineAfter + 0.3, "polling: \(polling)")
        }
    }

    // MARK: One controller

    func testInUseAnsweringAPollIsTerminal() throws {
        let token = Data(repeating: 0x5A, count: 8)
        let (f, a) = try setup(identity: WiFiClientIdentity(clientID: Data([1, 0, 0, 0, 0, 0, 0, 1]), name: "Studio Mac"),
                               token: token)
        XCTAssertEqual(a.execute(get(VC.SYS.PLATFORM, length: 7)).status, .ok)
        f.dropNotices = true
        let b = WiFiDeviceLink(serial: Self.serial, host: "127.0.0.1", port: f.port, token: token,
                               identity: WiFiClientIdentity(clientID: Data([2, 0, 0, 0, 0, 0, 0, 2]), name: "Kitchen Mac"),
                               tuning: fast())
        links.append(b)
        b.takeControl()
        XCTAssertEqual(b.execute(get(VC.SYS.PLATFORM, length: 7)).status, .ok)
        // The displaced Mac learns it from a poll's IN_USE.
        XCTAssertEqual(a.executePoll(get(VC.MEAS.LEVELS)).status, .noDevice)
        XCTAssertEqual(a.accessProblem, .controlTaken(by: nil))
        XCTAssertEqual(a.liveness, .offline)
        let seen = f.requestCount
        XCTAssertEqual(a.executePoll(get(VC.MEAS.LEVELS)).status, .noDevice)
        XCTAssertEqual(a.execute(get(VC.SYS.PLATFORM, length: 7)).status, .noDevice)
        XCTAssertEqual(f.requestCount, seen, "nothing more is sent")
        XCTAssertEqual(f.holderName, "Kitchen Mac")
    }

    func testControlTakenNoticeEndsALinkThatOnlyPolls() throws {
        let token = Data(repeating: 0x5A, count: 8)
        let (f, a) = try setup(identity: WiFiClientIdentity(clientID: Data([1, 0, 0, 0, 0, 0, 0, 1]), name: "Studio Mac"),
                               token: token)
        XCTAssertEqual(a.execute(get(VC.SYS.PLATFORM, length: 7)).status, .ok)
        let b = WiFiDeviceLink(serial: Self.serial, host: "127.0.0.1", port: f.port, token: token,
                               identity: WiFiClientIdentity(clientID: Data([2, 0, 0, 0, 0, 0, 0, 2]), name: "Kitchen Mac"),
                               tuning: fast())
        links.append(b)
        b.takeControl()
        XCTAssertEqual(b.execute(get(VC.SYS.PLATFORM, length: 7)).status, .ok)
        XCTAssertTrue(waitUntil { a.accessProblem == .controlTaken(by: "Kitchen Mac") })
        XCTAssertEqual(a.executePoll(get(VC.MEAS.LEVELS)).status, .noDevice)
    }

    func testPollBeforeHelloIsDroppedAndHelloGoesFirst() throws {
        let (f, l) = try setup(identity: WiFiClientIdentity(clientID: Data([3, 0, 0, 0, 0, 0, 0, 3]), name: "Mac"))
        l.start()
        // A fresh socket owes HELLO; a poll never claims control on its own.
        XCTAssertEqual(l.executePoll(get(VC.MEAS.LEVELS)).status, .timeout)
        XCTAssertTrue(waitUntil { l.engine.holdsControl })
        XCTAssertEqual(f.received.first?.request.type, .hello)
        XCTAssertEqual(f.received.filter { $0.command == VC.MEAS.LEVELS }.count, 0, "the dropped poll was never sent")
        XCTAssertEqual(l.executePoll(get(VC.MEAS.LEVELS)).status, .ok)
    }

    // MARK: Through the hub's router

    func testRouterSendsWiFiPollsBesideItsOrderedQueue() throws {
        var t = fast()
        t.pollDeadline = 0.5
        let (f, l) = try setup(tuning: t)
        _ = l.readIdentity()
        XCTAssertTrue(waitUntil { l.isConnected })
        let router = CommandRouter(handle: 1, device: l, policy: LinkPolicy.bundled!)
        let local = RouterSession(id: 1, role: .admin, exemptFromInflightCap: true)
        // A reliable GET whose replies are lost holds the ordered queue for its whole schedule.
        f.dropReply(count: 3) { $0.command == VC.SYS.SERIAL }
        let slow = expectation(description: "slow")
        router.submit(get(VC.SYS.SERIAL), session: local) { _ in slow.fulfill() }
        XCTAssertTrue(waitUntil(1) { f.received.contains { $0.command == VC.SYS.SERIAL } })
        var poll = get(VC.MEAS.LEVELS)
        poll.disposable = true
        let t0 = Date()
        let polled = expectation(description: "poll")
        router.submit(poll, session: local) { r in
            XCTAssertEqual(r.response.status, .ok)
            polled.fulfill()
        }
        wait(for: [polled], timeout: 1)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.2, "the poll did not queue behind the resends")
        wait(for: [slow], timeout: 3)

        // A remote session cannot mark polls: its display-telemetry GETs are treated as polls.
        f.dropReply { $0.command == VC.MEAS.LEVELS }
        let remote = RouterSession(id: 9, role: .admin, isRemote: true)
        let lost = expectation(description: "remote poll")
        router.submit(get(VC.MEAS.LEVELS), session: remote) { r in
            XCTAssertEqual(r.response.status, .timeout)
            lost.fulfill()
        }
        wait(for: [lost], timeout: 2)
        XCTAssertEqual(f.received.filter { $0.command == VC.MEAS.LEVELS }.count, 2, "sent once, not resent")
    }

    // MARK: Measured: frame delivery under a shared radio

    /// Frame delivery under Bluetooth-like Wi-Fi (seeded loss, jitter, 170 ms
    /// spikes): the view model's 60 ms tick (meter then spectrum, serial) while a
    /// slider drag sends a SET every 100 ms.  Before: one reliable FIFO lane on
    /// the old 250 ms x 4 schedule.  After: disposable polls beside reliable SETs.
    func testFrameDeliveryUnderBluetoothLikeConditions() throws {
        func run(disposable: Bool, seed: UInt64) throws -> (meter: Stats, spectrum: Stats, setWorst: TimeInterval) {
            var t = UDPControlTuning()
            if !disposable { t.resendSchedule = [0.25, 0.25, 0.25, 0.25] }
            t.helloInterval = 60
            let (f, l) = try setup(tuning: t)
            XCTAssertEqual(l.execute(get(VC.SYS.PLATFORM, length: 7)).status, .ok)
            f.conditions = .init(requestLoss: 0.025, replyLoss: 0.025, meanDelay: 0.048, jitter: 0.02,
                                 spikeChance: 0.04, spikeDelay: 0.17, seed: seed)
            let meter = Stats(), spectrum = Stats()
            let duration: TimeInterval = 6
            let start = Date()
            let stop = Flag()
            let drag = DispatchGroup()
            var setWorst: TimeInterval = 0
            DispatchQueue.global().async(group: drag) {
                var i: UInt8 = 0
                while !stop.isSet {
                    let t0 = Date()
                    _ = l.execute(self.set(VC.ROUTE.MASTER_VOLUME, Data([i, 0, 0, 0])))
                    setWorst = max(setWorst, Date().timeIntervalSince(t0))
                    i &+= 1
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
            var next = start
            while Date().timeIntervalSince(start) < duration {
                // A DispatchSourceTimer on a serial queue coalesces ticks while a handler blocks.
                let now = Date()
                if now < next { Thread.sleep(forTimeInterval: next.timeIntervalSince(now)) }
                next = max(next.addingTimeInterval(0.06), Date())
                let m = disposable ? l.executePoll(get(VC.MEAS.LEVELS, length: 23)) : l.execute(get(VC.MEAS.LEVELS, length: 23))
                if m.status == .ok { meter.add(Date()) }
                let s = disposable ? l.executePoll(get(VC.MEAS.RTA_BANDS, length: 64)) : l.execute(get(VC.MEAS.RTA_BANDS, length: 64))
                if s.status == .ok { spectrum.add(Date()) }
            }
            stop.set()
            _ = drag.wait(timeout: .now() + 3)
            meter.finish(start: start, end: Date()); spectrum.finish(start: start, end: Date())
            l.stop(); f.stop()
            return (meter, spectrum, setWorst)
        }
        var lines = ["frame delivery, 6 s per seed at a 60 ms poll plus a SET every 100 ms,",
                     "2.5 % loss each way, 48 +/- 20 ms, 4 % spikes of 170 ms:"]
        for seed: UInt64 in [42, 7, 2026] {
            let before = try run(disposable: false, seed: seed)
            let after = try run(disposable: true, seed: seed)
            for (name, r) in [("before", before), ("after ", after)] {
                lines.append(String(format: "  seed %4d %@  meter %@  spectrum %@  worst SET %.0f ms", seed, name,
                                    r.meter.description, r.spectrum.description, r.setWorst * 1000))
            }
            XCTAssertGreaterThan(after.meter.rate, before.meter.rate, "seed \(seed)")
            XCTAssertGreaterThan(after.spectrum.rate, before.spectrum.rate, "seed \(seed)")
            XCTAssertLessThan(after.setWorst, before.setWorst, "seed \(seed)")
            XCTAssertLessThan(after.setWorst, WiFiTuning.pollDeadline + 0.15, "a SET waits at most one poll deadline")
            XCTAssertLessThan(max(after.meter.longestGap, after.spectrum.longestGap), 1.0, "seed \(seed)")
        }
        let report = lines.joined(separator: "\n")
        print(report)
        add(XCTAttachment(string: report))
    }
}

// MARK: - Helpers

private final class Counter {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

private final class Flag {
    private let lock = NSLock()
    private var on = false
    func set() { lock.lock(); on = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return on }
}

/// Arrival times of one kind of frame: rate and longest gap.
private final class Stats: CustomStringConvertible {
    private var times: [Date] = []
    private(set) var rate = 0.0
    private(set) var longestGap = 0.0
    func add(_ t: Date) { times.append(t) }
    func finish(start: Date, end: Date) {
        let edges = [start] + times + [end]
        longestGap = zip(edges, edges.dropFirst()).map { $1.timeIntervalSince($0) }.max() ?? 0
        rate = Double(times.count) / end.timeIntervalSince(start)
    }
    var description: String {
        String(format: "%.1f frames/s, longest gap %.0f ms", rate, longestGap * 1000)
    }
}
