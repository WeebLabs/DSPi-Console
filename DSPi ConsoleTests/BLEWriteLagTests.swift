//
//  BLEWriteLagTests.swift
//  DSPi ConsoleTests
//
//  A slider drag over BLE control as the main screen makes it: SETs from the
//  drag, meter polls every 60 ms and the telemetry push, through the hub's
//  router into a fake device with a 60 ms round trip.  Measures how long the
//  device takes to hold the last value and how many stale values it applies.
//

import XCTest
@testable import DSPi_Console

/// What one simulated drag measured.
struct DragLagReport: CustomStringConvertible {
    var rate: Double
    var sent = 0
    var completed = 0
    var completedTwice = 0
    var appliedCount = 0
    /// Router backlog (submitted, not yet answered), sampled every 50 ms.
    var depthSamples: [Int] = []
    /// From the last value leaving the slider to the device holding it.
    var lastValueDelay: TimeInterval?
    /// Values other than the last that the device applied after the last left the slider.
    var staleAfterRelease = 0
    /// Anything the device applied after it applied the last value.
    var appliedAfterFinal = 0
    var meanExec: TimeInterval = 0
    var meterGets = 0
    var hellos = 0

    var maxDepth: Int { depthSamples.max() ?? 0 }
    var depthAtRelease = 0

    var description: String {
        let delay = lastValueDelay.map { String(format: "%.0f ms", $0 * 1000) } ?? "never"
        return String(format: "%.0f Hz drag: %d sent, %d applied, depth max %d (at release %d), "
                      + "last value held after %@, %d stale after release, %d after final, "
                      + "mean exec %.0f ms, %d meter GETs, %d HELLOs, %d completions (%d twice)",
                      rate, sent, appliedCount, maxDepth, depthAtRelease, delay, staleAfterRelease,
                      appliedAfterFinal, meanExec * 1000, meterGets, hellos, completed, completedTwice)
    }
}

final class BLEWriteLagTests: XCTestCase {
    private static let serial = "0123456789ABCDEF"
    private static let volume = VC.ROUTE.MASTER_VOLUME
    private static let levelsLength: UInt16 = 10 * 2 + 7

    /// The fake answers this long after a request; with the BLE hops it makes a 60 ms round trip.
    private static let replyDelay: TimeInterval = 0.055

    private final class Applied {
        private let lock = NSLock()
        private var items: [(at: Date, value: Float)] = []
        func add(_ v: Float) { lock.lock(); items.append((Date(), v)); lock.unlock() }
        var all: [(at: Date, value: Float)] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private final class Counter {
        private let lock = NSLock()
        private var done: [Int: Int] = [:]
        private(set) var submitted = 0
        func submit() { lock.lock(); submitted += 1; lock.unlock() }
        func complete(_ i: Int) { lock.lock(); done[i, default: 0] += 1; lock.unlock() }
        var completed: Int { lock.lock(); defer { lock.unlock() }; return done.count }
        var twice: Int { lock.lock(); defer { lock.unlock() }; return done.values.filter { $0 > 1 }.count }
        var outstanding: Int { lock.lock(); defer { lock.unlock() }; return submitted - done.count }
    }

    private static func float(_ d: Data) -> Float? {
        guard d.count == 4 else { return nil }
        return d.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
    }

    /// One drag of `duration` seconds at `rate` values a second, from -60 dB to 0 dB.
    func measureDrag(rate: Double, duration: TimeInterval = 3, telemetry: Bool = true) throws -> DragLagReport {
        let token = WiFiFakeDevice.randomToken()
        let fake = try WiFiFakeDevice(token: token)
        defer { fake.stop() }
        fake.telemetrySupported = telemetry
        fake.replyDelay = Self.replyDelay
        let applied = Applied()
        fake.setHandler = { cmd, _, payload in
            if cmd == Self.volume, let v = Self.float(payload) { applied.add(v) }
            return nil
        }

        let central = FakeBLECentral()
        central.fragmentData = 182
        let id = UUID()
        central.devicePorts[id] = fake.port
        let identity = WiFiClientIdentity(clientID: Data([1, 2, 3, 4, 5, 6, 7, 8]), name: "Console")
        let engine = UDPControlLink(carrier: BLECarrier(peripheralID: id, central: central, connectTimeout: 2),
                                    token: token, identity: identity, tuning: .bluetooth)
        let link = WiFiDeviceLink(serial: Self.serial, engine: engine, link: .ble)
        defer { link.stop() }
        link.start()
        guard case .success = link.readIdentity() else { throw XCTSkip("no identity") }
        link.wantsNotifications = true
        let router = CommandRouter(handle: 0, device: link, policy: LinkPolicy.bundled!)
        let session = RouterSession(id: 1, role: .admin, exemptFromInflightCap: true)

        // The view model's meter timer: LEVELS every 60 ms, SYSTEM_STATUS every 16th tick, each blocking.
        let pollQueue = DispatchQueue(label: "lag.poll")
        let meters = DispatchSource.makeTimerSource(queue: pollQueue)
        var tick = 0
        meters.schedule(deadline: .now(), repeating: 0.06)
        meters.setEventHandler {
            func poll(_ cmd: VendorCommand, _ length: UInt16) {
                var r = LinkCmdRequest(tag: 0, handle: 0, direction: .get, bRequest: cmd.number,
                                       wIndex: cmd.usbIndex, wLength: length)
                r.disposable = true
                let sem = DispatchSemaphore(value: 0)
                router.submit(r, session: session) { _ in sem.signal() }
                _ = sem.wait(timeout: .now() + 10)
            }
            poll(VC.MEAS.LEVELS, Self.levelsLength)
            tick = (tick + 1) & 0x0F
            if tick == 0 { poll(VC.SYS.SYSTEM_STATUS, 16) }
        }
        meters.resume()
        defer { meters.cancel() }
        // Long enough for the telemetry subscription to settle, as on a screen already open.
        Thread.sleep(forTimeInterval: 2.0)
        let getsBefore = fake.gets(of: VC.MEAS.LEVELS)
        let hellosBefore = fake.received.filter { $0.request.type == .hello }.count

        let counter = Counter()
        var report = DragLagReport(rate: rate)
        let count = Int(rate * duration)
        let values = (0..<count).map { Float(-60 + 60 * Double($0) / Double(count - 1)) }
        let start = Date()
        let sampler = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "lag.sample"))
        var samples: [Int] = []
        let sampleLock = NSLock()
        sampler.schedule(deadline: .now(), repeating: 0.05)
        sampler.setEventHandler { sampleLock.lock(); samples.append(counter.outstanding); sampleLock.unlock() }
        sampler.resume()

        // The drag: each value as the slider hands it over, fire and forget like DeviceTransport.send.
        var release = Date()
        for (i, v) in values.enumerated() {
            let due = start.addingTimeInterval(Double(i) / rate)
            let wait = due.timeIntervalSinceNow
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            var f = v
            let r = LinkCmdRequest(tag: UInt16(i), handle: 0, direction: .set, bRequest: Self.volume.number,
                                   wIndex: Self.volume.usbIndex, payload: Data(bytes: &f, count: 4))
            counter.submit()
            if i == values.count - 1 { release = Date(); report.depthAtRelease = counter.outstanding }
            router.submit(r, session: session) { _ in counter.complete(i) }
        }
        let final = values.last!

        // Wait for the device to hold the last value and for every completion.
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, counter.outstanding > 0 || !applied.all.contains(where: { $0.value == final }) {
            Thread.sleep(forTimeInterval: 0.01)
        }
        Thread.sleep(forTimeInterval: 0.3)
        sampler.cancel()

        let log = applied.all
        report.sent = count
        report.completed = counter.completed
        report.completedTwice = counter.twice
        report.appliedCount = log.count
        sampleLock.lock(); report.depthSamples = samples; sampleLock.unlock()
        if let i = log.firstIndex(where: { $0.value == final }) {
            report.lastValueDelay = log[i].at.timeIntervalSince(release)
            report.appliedAfterFinal = log.count - i - 1
        }
        report.staleAfterRelease = log.filter { $0.at > release && $0.value != final }.count
        let stats = router.stats
        report.meanExec = stats.executed > 0 ? stats.totalExecTime / Double(stats.executed) : 0
        report.meterGets = fake.gets(of: VC.MEAS.LEVELS) - getsBefore
        report.hellos = fake.received.filter { $0.request.type == .hello }.count - hellosBefore
        router.shutdown()
        return report
    }

    func testDragOverBLEReachesTheLastValueQuickly() throws {
        for rate in [30.0, 60.0] {
            let r = try measureDrag(rate: rate)
            print("BLE write lag: \(r)")
            XCTAssertEqual(r.completed, r.sent, "every write answered")
            XCTAssertEqual(r.completedTwice, 0, "every write answered once")
            XCTAssertEqual(r.appliedAfterFinal, 0, "nothing after the last value")
            XCTAssertNotNil(r.lastValueDelay)
            XCTAssertLessThan(r.lastValueDelay ?? 99, 0.25, "about one to two round trips")
            XCTAssertLessThanOrEqual(r.staleAfterRelease, 1, "at most the write already in flight")
        }
    }

    /// No telemetry push: every meter read is a GET, and must not hold a write back.
    func testDragOverBLEWithMetersPolledAsGets() throws {
        let r = try measureDrag(rate: 60, telemetry: false)
        print("BLE write lag, meters as GETs: \(r)")
        XCTAssertGreaterThan(r.meterGets, 0)
        XCTAssertEqual(r.completed, r.sent)
        XCTAssertEqual(r.appliedAfterFinal, 0)
        XCTAssertLessThan(r.lastValueDelay ?? 99, 0.25)
        XCTAssertLessThanOrEqual(r.staleAfterRelease, 1)
    }
}

// MARK: - Latest-wins writes in the router

/// Records what reached it; `gate` holds the first call so the rest queue.
private final class RecordingDevice: HubDevice {
    var info = HubDeviceInfo(serial: "E46058388B1A2E2C", platform: 1, firmware: "1.1.7",
                             outputs: 9, inputs: 8, wireVersion: 30, link: .ble)
    var generation: UInt64 = 0
    var isConnected = true
    var status: LinkStatus = .ok
    let gate = DispatchSemaphore(value: 0)
    let entered = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var log: [LinkCmdRequest] = []
    private var gated = true

    func execute(_ request: LinkCmdRequest) -> LinkCmdResponse {
        lock.lock(); let wait = gated; gated = false; lock.unlock()
        entered.signal()
        if wait { gate.wait() }
        lock.lock(); log.append(request); lock.unlock()
        return LinkCmdResponse(tag: request.tag, status: status)
    }

    var executed: [LinkCmdRequest] { lock.lock(); defer { lock.unlock() }; return log }
}

final class WriteCoalescingTests: XCTestCase {
    private let admin = RouterSession(id: 1, role: .admin, exemptFromInflightCap: true)

    private func set(_ cmd: VendorCommand, value: UInt16 = 0, tag: UInt16, _ byte: UInt8) -> LinkCmdRequest {
        LinkCmdRequest(tag: tag, handle: 0, direction: .set, bRequest: cmd.number, wValue: value,
                       wIndex: cmd.usbIndex, payload: Data([byte, 0, 0, 0]))
    }

    /// Holds the device on a first write, queues `requests` behind it, then lets all run.
    private func run(_ device: RecordingDevice, _ requests: [(LinkCmdRequest, RouterSession)])
        -> [UInt16: [LinkCmdResponse]] {
        let router = CommandRouter(handle: 0, device: device, policy: LinkPolicy.bundled!)
        let lock = NSLock()
        var answers: [UInt16: [LinkCmdResponse]] = [:]
        let done = expectation(description: "answered")
        done.expectedFulfillmentCount = requests.count + 1
        router.submit(set(VC.ROUTE.USER_VOLUME, tag: 999, 0), session: admin) { _ in done.fulfill() }
        device.entered.wait()
        for (r, session) in requests {
            router.submit(r, session: session) { result in
                lock.lock(); answers[r.tag, default: []].append(result.response); lock.unlock()
                done.fulfill()
            }
        }
        device.gate.signal()
        wait(for: [done], timeout: 5)
        return answers
    }

    func testOnlyTheNewestWaitingValueRunsAndEveryWriteIsAnsweredOnce() {
        let device = RecordingDevice()
        let volume = VC.ROUTE.MASTER_VOLUME, gain = VC.ROUTE.OUTPUT_GAIN
        let answers = run(device, [(set(volume, tag: 1, 1), admin), (set(gain, value: 2, tag: 2, 2), admin),
                                   (set(volume, tag: 3, 3), admin), (set(volume, tag: 4, 4), admin)])
        let ran = device.executed.dropFirst().map { ($0.commandID, $0.payload.first!) }
        XCTAssertEqual(ran.map { $0.1 }, [2, 4], "the other parameter keeps its place; the newest volume goes last")
        XCTAssertEqual(answers.count, 4)
        XCTAssertTrue(answers.values.allSatisfy { $0.count == 1 && $0[0].status == .ok })
    }

    func testASupersededWriteAnswersWithTheOutcomeOfTheOneThatReplacedIt() {
        let device = RecordingDevice()
        device.status = .vcValue
        let volume = VC.ROUTE.MASTER_VOLUME
        let answers = run(device, [(set(volume, tag: 1, 1), admin), (set(volume, tag: 2, 2), admin)])
        XCTAssertEqual(answers[1]?.first?.status, .vcValue)
        XCTAssertEqual(answers[1]?.first?.tag, 1)
        XCTAssertEqual(answers[2]?.first?.status, .vcValue)
    }

    func testDifferentAddressesAndSessionsAreNeverMerged() {
        let device = RecordingDevice()
        let gain = VC.ROUTE.OUTPUT_GAIN
        let other = RouterSession(id: 2, role: .admin, exemptFromInflightCap: true)
        _ = run(device, [(set(gain, value: 0, tag: 1, 1), admin), (set(gain, value: 1, tag: 2, 2), admin),
                         (set(gain, value: 0, tag: 3, 3), other)])
        XCTAssertEqual(device.executed.dropFirst().map { $0.payload.first! }, [1, 2, 3])
    }

    func testActionsAndStructureKeepEveryWrite() {
        XCTAssertFalse(CommandRouter.coalescesRepeats(set(VC.SYS.STATS_RESET, tag: 0, 1)))
        XCTAssertFalse(CommandRouter.coalescesRepeats(set(VC.MEAS.SIGGEN_CONFIG, tag: 0, 1)))
        XCTAssertFalse(CommandRouter.coalescesRepeats(set(VC.INPUT.SPDIF_RX_ENABLE, tag: 0, 1)))
        XCTAssertFalse(CommandRouter.coalescesRepeats(set(VC.RADIO.BT_REMOTE, tag: 0, 1)))
        XCTAssertFalse(CommandRouter.coalescesRepeats(set(VC.STORE.ALL_PARAMS_CHUNK, tag: 0, 1)))
        XCTAssertFalse(CommandRouter.coalescesRepeats(set(VC.SYS.DEVICE_NAME, tag: 0, 1)), "flash")
        XCTAssertTrue(CommandRouter.coalescesRepeats(set(VC.ROUTE.MASTER_VOLUME, tag: 0, 1)))
        XCTAssertTrue(CommandRouter.coalescesRepeats(set(VC.FILTER.BAND, tag: 0, 1)))

        let device = RecordingDevice()
        let reset = VC.SYS.STATS_RESET
        _ = run(device, [(set(reset, tag: 1, 1), admin), (set(reset, tag: 2, 1), admin)])
        XCTAssertEqual(device.executed.count, 3, "both resets ran")
    }
}
