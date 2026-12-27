//
//  WiFiAdoptionTests.swift
//  DSPi ConsoleTests
//
//  Adoption against an in-process fake of a radio build's RADIO page.  No
//  USB, no network.  Keychain items and defaults use test-only names.
//

import XCTest
import Combine
@testable import DSPi_Console

/// Answers the RADIO page like firmware with DSPI_RADIO, from in-memory
/// state, and records every SET.  Deferred writes show as pending for a few reads.
private final class FakeRadioDevice: DeviceTransport {
    struct SetRecord { let command: UInt16; let value: UInt16; let data: Data }
    enum JoinOutcome {
        case joins(addressAfterPolls: Int?)
        case fails(reason: UInt8)
        case retries(reason: UInt8)
    }

    private let lock = NSLock()
    var radioPresent = true
    /// false: a missing RADIO page shows only as VC_ERR_UNKNOWN, not via PAGE_COMMANDS.
    var pageListKnown = true
    var serial = "0123456789ABCDEF"
    var mac: [UInt8] = [0x02, 0, 0, 0, 0, 0x01]
    var ip: [UInt8] = [192, 0, 2, 10]
    var outcome = JoinOutcome.joins(addressAfterPolls: 1)
    var deviceToken: Data?
    var ctrlBits: UInt8 = 0
    var storedPort: UInt16 = 0
    /// Statuses to answer SETs of a command with, in order, before applying one.
    var setScript: [UInt16: [LinkStatus]] = [:]
    /// Stored Bluetooth pairings (BT_AUDIO_STATUS byte 25) and the WL_SOURCES Bluetooth row.
    var bonds: UInt8 = 0
    var btConfig: UInt8 = 0
    /// RADIO.WIFI_COUNTRY GET: the code in use and the "refused, fell back to XX" flag.
    var countryInUse: [UInt8] = Array("DE".utf8)
    var countryRefused = false
    var countryAnswers = true
    var wifiEnable = true
    /// A queued write never lands, as a stuck flash write.
    var writeNeverLands = false
    /// Answer every request NO_DEVICE once this many more SETs have been applied (0: now).
    var unplugAfterSets: Int?
    private var unplugged = false

    /// The stored network.  A stage starts from it, so a key that is not sent is kept.
    private struct Network: Equatable { var ssid: [UInt8] = [], key: [UInt8] = [], security: UInt8 = 0 }
    private var staged: Network?
    private var network = Network()
    private var ssid: [UInt8] { network.ssid }
    private var state: UInt8 = 0, reason: UInt8 = 0
    private var joins: UInt16 = 0, attempts: UInt16 = 0
    /// The firmware starts a new join, counting from zero, only when a write changed the settings.
    private var restartOnLanding = false
    /// Status reads one join attempt lasts.
    var attemptReads = 1
    private var attemptReadsLeft = 0
    private var pendingReads = 0
    private var netPolls = 0
    private var _sets: [SetRecord] = []
    private var _reads = 0

    var sets: [SetRecord] { lock.lock(); defer { lock.unlock() }; return _sets }
    var reads: Int { lock.lock(); defer { lock.unlock() }; return _reads }
    func sets(of command: VendorCommand) -> [SetRecord] { sets.filter { $0.command == command.id } }

    var attemptCount: UInt16 { lock.lock(); defer { lock.unlock() }; return attempts }
    var joinCount: UInt16 { lock.lock(); defer { lock.unlock() }; return joins }
    var storedKey: Data { lock.lock(); defer { lock.unlock() }; return Data(network.key) }

    // MARK: DeviceTransport

    var session: LinkSessionID = 1
    var generation: UInt64 = 1
    var isConnected: Bool { true }
    var isConnectedPublisher: AnyPublisher<Bool, Never> { Just(true).eraseToAnyPublisher() }
    var availableDevices: [DSPiDevice] = []
    var availableDevicesPublisher: AnyPublisher<[DSPiDevice], Never> { Just([]).eraseToAnyPublisher() }
    var selectedDevice: DSPiDevice? = nil
    var selectedDevicePublisher: AnyPublisher<DSPiDevice?, Never> { Just(nil).eraseToAnyPublisher() }
    var errorMessage: String? = nil
    var errorMessagePublisher: AnyPublisher<String?, Never> { Just(nil).eraseToAnyPublisher() }
    var deviceProtocol: DeviceProtocolState { .paged(major: 1, minor: 0) }
    var deviceProtocolPublisher: AnyPublisher<DeviceProtocolState, Never> {
        Just(.paged(major: 1, minor: 0)).eraseToAnyPublisher()
    }
    func selectDevice(_ device: DSPiDevice) {}
    func reconnect() {}
    func disconnect() {}
    func markDisconnected() {}
    func sendControlRequest(request: UInt8, value: UInt16, index: UInt16, data: Data) {}
    func addNotificationObserver(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable {
        AnyCancellable {}
    }

    func implements(_ command: VendorCommand, set: Bool) -> Bool? {
        if command.id >> 8 == 0x0D, !radioPresent, pageListKnown { return false }
        return nil
    }

    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> {
        let id = (index & 0xFF00) | UInt16(request)
        lock.lock(); defer { lock.unlock() }
        _reads += 1
        if let n = unplugAfterSets, n <= 0 { unplugged = true }
        if unplugged { return .failure(.noDevice) }
        if id >> 8 == 0x0D, !radioPresent { return .failure(.vcUnknown) }
        var out = [UInt8](repeating: 0, count: Int(length))
        switch id {
        case VC.SYS.SERIAL.id:
            for (i, b) in serial.utf8.prefix(out.count).enumerated() { out[i] = b }
        case VC.RADIO.STATUS.id:
            out[12..<18] = mac[0..<6]
        case VC.RADIO.WIFI_STATUS.id:
            let pending = pendingReads > 0 || writeNeverLands && !_sets.isEmpty
            if pendingReads > 0 { pendingReads -= 1 } else if !pending { stepJoin() }
            out[0] = state; out[1] = reason; out[2] = 2
            out[3] = (ssid.isEmpty ? 0 : 0x11) | (wifiEnable ? 0x02 : 0) | (pending ? 0x04 : 0)
            out[4] = UInt8(bitPattern: -50); out[5] = 6
            put16(&out, 12, attempts); put16(&out, 14, joins)
        case VC.RADIO.WIFI_SSID.id:
            out[0] = UInt8(ssid.count)
            for (i, b) in ssid.enumerated() { out[1 + i] = b }
        case VC.RADIO.NET_STATUS.id:
            if state == 3, case .joins(let after?) = outcome {
                netPolls += 1
                if netPolls >= after { out[1] = 0x03; out[4..<8] = ip[0..<4] }
            }
        case VC.RADIO.CTRL_CONFIG.id:
            out[0] = ctrlBits
            out[1] = (deviceToken != nil ? 1 : 0) | (pendingReads > 0 ? 2 : 0) | (ctrlBits & 1 != 0 ? 4 : 0)
                | (ctrlBits & 5 == 5 ? 8 : 0)
            put16(&out, 2, storedPort)
            put16(&out, 4, storedPort == 0 ? WiFiTuning.defaultPort : storedPort)
        case VC.RADIO.WL_SOURCES.id:
            let reply = [UInt8](WLSourcesFixture.reply(bluetooth: .init(inEffect: btConfig)))
            for (i, b) in reply.prefix(out.count).enumerated() { out[i] = b }
        case VC.RADIO.BT_AUDIO_STATUS.id:
            out[0] = btConfig & 1
            out[25] = bonds
        case VC.RADIO.WIFI_COUNTRY.id:
            guard countryAnswers else { return .failure(.vcUnknown) }
            // Bytes 0-1 are the ignored stored code: deliberately different from the one in use.
            out[0..<2] = [0x47, 0x42]; out[2..<4] = countryInUse[0..<2]; out[4] = countryRefused ? 1 : 0
        default:
            break
        }
        return .success(Data(out))
    }

    func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                           completion: @escaping (LinkStatus) -> Void) {
        let id = (index & 0xFF00) | UInt16(request)
        lock.lock()
        if let n = unplugAfterSets, n <= 0 { unplugged = true }
        if unplugged { lock.unlock(); completion(.noDevice); return }
        _sets.append(SetRecord(command: id, value: value, data: data))
        if id >> 8 == 0x0D, !radioPresent { lock.unlock(); completion(.vcUnknown); return }
        if var script = setScript[id], !script.isEmpty {
            let status = script.removeFirst()
            setScript[id] = script
            if status != .ok { lock.unlock(); completion(status); return }
        }
        let status = apply(id, value, data)
        if let n = unplugAfterSets { unplugAfterSets = n - 1 }
        lock.unlock()
        completion(status)
    }

    @discardableResult
    private func apply(_ id: UInt16, _ value: UInt16, _ data: Data) -> LinkStatus {
        let b = [UInt8](data)
        switch id {
        case VC.RADIO.WIFI_SSID.id:
            if staged == nil { staged = network }
            staged?.ssid = b
        case VC.RADIO.WIFI_PASSPHRASE.id:
            var stage = staged ?? network
            stage.key = value == 0 ? b : stage.key + b
            staged = stage
        case VC.RADIO.WIFI_COMMIT.id:
            guard var new = staged else { return .vcState }
            staged = nil
            if b[0] == 1 { new.key = [] }
            new.security = b[0] == 0 ? (new.key.isEmpty ? 1 : 2) : b[0]
            if new != network { restartOnLanding = true; netPolls = 0 }
            network = new; pendingReads = 2
        case VC.RADIO.WIFI_ENABLE.id:
            let on = b[0] != 0
            if on != wifiEnable { restartOnLanding = true }
            wifiEnable = on; pendingReads = 2
        case VC.RADIO.WIFI_FORGET.id:
            // As wireless_wifi_forget: 0 network, 1 every radio setting, 2 pairings only.
            switch b.first {
            case 0:
                network = Network(); state = 0; reason = 0; pendingReads = 2
            case 1:
                network = Network(); state = 0; reason = 0
                wifiEnable = true
                deviceToken = nil; ctrlBits = 0; storedPort = 0
                btConfig = 0; bonds = 0; pendingReads = 2
            case 2:
                if bonds > 0 { bonds = 0; pendingReads = 2 }
            default:
                return .vcValue
            }
        case VC.RADIO.CTRL_TOKEN.id:
            deviceToken = b.allSatisfy { $0 == 0 } ? nil : data; pendingReads = 2
        case VC.RADIO.CTRL_CONFIG.id:
            ctrlBits = b[0]; storedPort = UInt16(b[2]) | UInt16(b[3]) << 8; pendingReads = 2
        default: break
        }
        return .ok
    }

    private func stepJoin() {
        if restartOnLanding {
            restartOnLanding = false
            state = wifiEnable && !ssid.isEmpty ? 1 : 0; reason = 0; attempts = 0
            return
        }
        switch state {
        case 1, 4:   // a retry keeps the last reason
            state = 2; attempts &+= 1; attemptReadsLeft = attemptReads
        case 2:
            attemptReadsLeft -= 1
            guard attemptReadsLeft <= 0 else { return }
            switch outcome {
            case .joins: state = 3; reason = 0; joins &+= 1
            case .fails(let r): state = 5; reason = r
            case .retries(let r): state = 4; reason = r
            }
        default: break
        }
    }

    private func put16(_ b: inout [UInt8], _ i: Int, _ v: UInt16) {
        b[i] = UInt8(truncatingIfNeeded: v); b[i + 1] = UInt8(truncatingIfNeeded: v >> 8)
    }
}

final class WiFiAdoptionTests: XCTestCase {
    private let serial = "0123456789ABCDEF"
    private var tokens: WiFiTokenStore!
    private var defaultsSuite: String!
    private var defaults: UserDefaults!
    private var records: WiFiDeviceRecords!
    private var fake: FakeRadioDevice!
    private var states: [WiFiAdoptionState] = []
    private var bag = Set<AnyCancellable>()

    private let fast = WiFiAdoptionTiming(setTimeout: 3, writeTimeout: 2, writePoll: 0.005,
                                          joinTimeout: 2, joinPoll: 0.005, notFoundAttempts: 3,
                                          addressTimeout: 0.3, addressPoll: 0.01,
                                          liveTimeout: 1, livePoll: 0.005,
                                          busyAttempts: 10, busyInterval: 0.01)

    override func setUp() {
        super.setUp()
        tokens = WiFiTokenStore(service: "com.weeblabs.dspi-console.tests.wifi-adoption.\(UUID().uuidString)")
        defaultsSuite = "com.weeblabs.dspi-console.tests.wifi-records.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
        records = WiFiDeviceRecords(defaults: defaults)
        fake = FakeRadioDevice()
        states = []
    }

    override func tearDown() {
        tokens.removeToken(forSerial: serial)
        defaults.removePersistentDomain(forName: defaultsSuite)
        bag.removeAll()
        super.tearDown()
    }

    private func makeModel(usb: Bool = true) -> WiFiAdoption {
        let m = WiFiAdoption(transport: fake, isLocalUSB: { usb }, tokens: tokens, records: records,
                             bleRecords: BLEDeviceRecords(defaults: defaults), timing: fast)
        m.$state.sink { [weak self] in self?.states.append($0) }.store(in: &bag)
        return m
    }

    /// Runs the main run loop until the action finishes and its state lands.
    private func finish(_ m: WiFiAdoption, timeout: TimeInterval = 10) {
        let deadline = Date().addingTimeInterval(timeout)
        while m.isWorking, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertFalse(m.isWorking, "action did not finish")
    }

    private func newPassphrase() -> String { "pw-" + UUID().uuidString }   // 39 bytes: both halves

    private func assertNoSecret(_ secret: String, in m: WiFiAdoption, file: StaticString = #filePath, line: UInt = #line) {
        for s in states {
            XCTAssertFalse(String(describing: s).contains(secret), file: file, line: line)
            XCTAssertFalse(String(reflecting: s).contains(secret), file: file, line: line)
            if case .failed(let e) = s { XCTAssertFalse(e.userMessage.contains(secret), file: file, line: line) }
        }
        XCTAssertFalse(String(reflecting: m.snapshot as Any).contains(secret), file: file, line: line)
        for child in Mirror(reflecting: m).children {
            XCTAssertFalse(String(reflecting: child.value).contains(secret), file: file, line: line)
        }
    }

    // MARK: Happy path

    func testJoinThenEnableControl() throws {
        let m = makeModel()
        m.refresh(); finish(m)
        guard case .ready(let first) = m.state else { return XCTFail("\(m.state)") }
        XCTAssertEqual(first.serial, serial)
        XCTAssertEqual(first.mac, "02:00:00:00:00:01")
        XCTAssertEqual(first.tokenState, .notSet)
        XCTAssertNil(first.ipAddress)

        let pass = newPassphrase()
        m.join(ssid: "ExampleNet", passphrase: pass, security: .wpa2); finish(m)
        XCTAssertEqual(m.state, .joined)
        XCTAssertEqual(m.snapshot?.ipAddress, "192.0.2.10")
        XCTAssertEqual(m.snapshot?.ssid, "ExampleNet")
        XCTAssertEqual(m.snapshot?.rssi, -50)
        XCTAssertEqual(m.snapshot?.channel, 6)

        let order = fake.sets.map { $0.command }
        XCTAssertEqual(order, [VC.RADIO.WIFI_SSID.id, VC.RADIO.WIFI_PASSPHRASE.id,
                               VC.RADIO.WIFI_PASSPHRASE.id, VC.RADIO.WIFI_COMMIT.id])
        XCTAssertTrue(fake.sets(of: VC.RADIO.WIFI_COUNTRY).isEmpty)
        XCTAssertEqual(fake.sets(of: VC.RADIO.WIFI_SSID).first?.data, Data("ExampleNet".utf8))
        let halves = fake.sets(of: VC.RADIO.WIFI_PASSPHRASE)
        XCTAssertEqual(halves.map { $0.value }, [0, 1])
        XCTAssertEqual(halves[0].data, Data(pass.utf8.prefix(32)))
        XCTAssertEqual(halves[1].data, Data(pass.utf8.dropFirst(32)))
        XCTAssertEqual(fake.sets(of: VC.RADIO.WIFI_COMMIT).first?.data, Data([2]))

        m.enableControl(); finish(m)
        XCTAssertEqual(m.state, .controlOn)
        let tokenSet = try XCTUnwrap(fake.sets(of: VC.RADIO.CTRL_TOKEN).first)
        XCTAssertEqual(tokenSet.data.count, 8)
        XCTAssertEqual(tokenSet.data, tokens.token(forSerial: serial))
        XCTAssertEqual(fake.sets(of: VC.RADIO.CTRL_CONFIG).map { $0.data }, [Data([1, 0, 0, 0])])
        XCTAssertEqual(m.snapshot?.tokenState, .setOnThisMac)
        XCTAssertEqual(m.snapshot?.controlLive, true)

        let rec = try XCTUnwrap(records.record(forSerial: serial))
        XCTAssertEqual(rec.mac, "02:00:00:00:00:01")
        XCTAssertEqual(rec.port, WiFiTuning.defaultPort)
        XCTAssertEqual(rec.lastHost, "192.0.2.10")
        XCTAssertEqual(records.record(forMAC: "02:00:00:00:00:01")?.serial, serial)
        XCTAssertNil(defaults.dictionaryRepresentation().values.first { "\($0)".contains(tokenSet.data.base64EncodedString()) })

        assertNoSecret(pass, in: m)
    }

    func testCustomPortAndDisableKeepsIt() {
        let m = makeModel()
        m.enableControl(port: 50000); finish(m)
        XCTAssertEqual(m.state, .controlOn)
        XCTAssertEqual(fake.sets(of: VC.RADIO.CTRL_CONFIG).last?.data, Data([1, 0, 0x50, 0xC3]))
        XCTAssertEqual(records.record(forSerial: serial)?.port, 50000)

        m.disableControl(); finish(m)
        guard case .ready(let snap) = m.state else { return XCTFail("\(m.state)") }
        XCTAssertEqual(fake.sets(of: VC.RADIO.CTRL_CONFIG).last?.data, Data([0, 0, 0x50, 0xC3]))
        XCTAssertFalse(snap.controlEnabled)
        XCTAssertTrue(tokens.hasToken(forSerial: serial))
    }

    func testOpenModeSetsOnlyItsBitAndKeepsThePort() {
        let m = makeModel()
        m.enableControl(port: 50000); finish(m)
        fake.ctrlBits |= 0x02   // BLE control, which open mode must not touch

        m.setOpenMode(true); finish(m)
        guard case .ready(let on) = m.state else { return XCTFail("\(m.state)") }
        XCTAssertEqual(fake.sets(of: VC.RADIO.CTRL_CONFIG).last?.data, Data([0x07, 0, 0x50, 0xC3]))
        XCTAssertTrue(on.openMode)
        XCTAssertTrue(on.openModeLive)
        XCTAssertTrue(states.contains(.changingOpenMode))

        m.setOpenMode(false); finish(m)
        guard case .ready(let off) = m.state else { return XCTFail("\(m.state)") }
        XCTAssertEqual(fake.sets(of: VC.RADIO.CTRL_CONFIG).last?.data, Data([0x03, 0, 0x50, 0xC3]))
        XCTAssertFalse(off.openMode)
        XCTAssertTrue(tokens.hasToken(forSerial: serial))
    }

    func testOpenModeIsRefusedOffUSB() {
        let m = makeModel(usb: false)
        m.setOpenMode(true); finish(m)
        XCTAssertEqual(m.state, .failed(.notOverUSB))
        XCTAssertTrue(fake.sets(of: VC.RADIO.CTRL_CONFIG).isEmpty)
    }

    func testSettingUpControlKeepsOpenMode() {
        fake.ctrlBits = 0x04
        let m = makeModel()
        m.enableControl(); finish(m)
        XCTAssertEqual(m.state, .controlOn)
        XCTAssertEqual(fake.sets(of: VC.RADIO.CTRL_CONFIG).last?.data, Data([0x05, 0, 0, 0]))
        XCTAssertEqual(m.snapshot?.openMode, true)

        m.disableControl(); finish(m)
        XCTAssertEqual(fake.sets(of: VC.RADIO.CTRL_CONFIG).last?.data, Data([0x04, 0, 0, 0]))
        XCTAssertEqual(m.snapshot?.openMode, true)
    }

    func testForgetNetwork() {
        let m = makeModel()
        m.join(ssid: "ExampleNet", passphrase: newPassphrase()); finish(m)
        XCTAssertEqual(m.state, .joined)
        m.forgetNetwork(); finish(m)
        XCTAssertEqual(fake.sets(of: VC.RADIO.WIFI_FORGET).map { $0.data }, [Data([0])])
        guard case .ready(let snap) = m.state else { return XCTFail("\(m.state)") }
        XCTAssertNil(snap.ssid)
    }

    // MARK: Join failures

    func testWrongPassphrase() {
        for reason: UInt8 in [2, 3] {   // AUTH_FAILED, HANDSHAKE
            fake = FakeRadioDevice()
            fake.outcome = .fails(reason: reason)
            let m = makeModel()
            let pass = newPassphrase()
            m.join(ssid: "ExampleNet", passphrase: pass, security: .wpa2); finish(m)
            XCTAssertEqual(m.state, .failed(.wrongPassphrase))
            assertNoSecret(pass, in: m)
        }
    }

    func testNetworkNotFound() {
        fake.outcome = .retries(reason: 1)
        let m = makeModel()
        m.join(ssid: "ExampleNet", passphrase: newPassphrase()); finish(m)
        XCTAssertEqual(m.state, .failed(.networkNotFound))
    }

    func testFailedJoinShowsTheStoredNetwork() {
        fake.outcome = .retries(reason: 1)
        let m = makeModel()
        m.refresh(); finish(m)
        XCTAssertNotEqual(m.snapshot?.ssid, "ExampleNet")
        m.join(ssid: "ExampleNet", passphrase: newPassphrase()); finish(m)
        XCTAssertEqual(m.state, .failed(.networkNotFound))
        XCTAssertEqual(m.snapshot?.ssid, "ExampleNet")
    }

    /// Two misses then a join: the count left by an earlier failure must not end the new one early.
    func testNotFoundCountsTheNewJoinsAttempts() {
        fake.outcome = .retries(reason: 1)
        let m = makeModel()
        m.join(ssid: "WrongNet", passphrase: newPassphrase()); finish(m)
        XCTAssertEqual(m.state, .failed(.networkNotFound))
        for _ in 0..<6 { m.refresh(); finish(m) }   // the device keeps trying meanwhile
        XCTAssertGreaterThan(fake.attemptCount, 3)

        m.join(ssid: "ExampleNet", passphrase: newPassphrase()); finish(m)
        XCTAssertEqual(m.state, .failed(.networkNotFound))
        XCTAssertGreaterThanOrEqual(fake.attemptCount, 3)
    }

    func testJoiningTheConnectedNetworkAgainSucceeds() {
        let m = makeModel()
        let pass = newPassphrase()
        m.join(ssid: "ExampleNet", passphrase: pass); finish(m)
        XCTAssertEqual(m.state, .joined)
        m.join(ssid: "ExampleNet", passphrase: pass); finish(m)
        XCTAssertEqual(m.state, .joined)
        XCTAssertEqual(fake.joinCount, 1, "The device had no reason to join again")
        XCTAssertTrue(fake.sets(of: VC.RADIO.WIFI_ENABLE).isEmpty)
    }

    func testSameNetworkAfterAFailureIsTriedAgain() {
        fake.outcome = .fails(reason: 2)
        let m = makeModel()
        let pass = newPassphrase()
        m.join(ssid: "ExampleNet", passphrase: pass); finish(m)
        XCTAssertEqual(m.state, .failed(.wrongPassphrase))
        fake.outcome = .joins(addressAfterPolls: 1)
        m.join(ssid: "ExampleNet", passphrase: pass); finish(m)
        XCTAssertEqual(m.state, .joined)
        XCTAssertEqual(fake.sets(of: VC.RADIO.WIFI_ENABLE).map(\.data), [Data([0]), Data([1])])
        XCTAssertEqual(m.snapshot?.wifiEnabled, true)
    }

    func testANewNetworkNeedsNoWiFiRestart() {
        fake.outcome = .fails(reason: 2)
        let m = makeModel()
        m.join(ssid: "ExampleNet", passphrase: newPassphrase()); finish(m)
        fake.outcome = .joins(addressAfterPolls: 1)
        m.join(ssid: "ExampleNet", passphrase: newPassphrase()); finish(m)
        XCTAssertEqual(m.state, .joined)
        XCTAssertTrue(fake.sets(of: VC.RADIO.WIFI_ENABLE).isEmpty)
    }

    /// The failure is seen as the next attempt starts, so the row reads "Connecting" until it is read again.
    func testFollowingAFailedJoinKeepsTheErrorAndUpdatesTheRow() {
        fake.outcome = .retries(reason: 1)
        fake.attemptReads = 4
        let m = makeModel()
        m.join(ssid: "ExampleNet", passphrase: newPassphrase()); finish(m)
        XCTAssertEqual(m.state, .failed(.networkNotFound))
        XCTAssertEqual(m.snapshot?.wifiState, .joining)
        follow(m) { m.snapshot?.wifiState == .retryWait }
        XCTAssertEqual(m.snapshot?.wifiState, .retryWait)
        XCTAssertEqual(m.state, .failed(.networkNotFound))
    }

    func testFollowingAFailedJoinThatThenConnects() {
        fake.outcome = .retries(reason: 1)
        fake.attemptReads = 4
        let m = makeModel()
        m.join(ssid: "ExampleNet", passphrase: newPassphrase()); finish(m)
        XCTAssertEqual(m.state, .failed(.networkNotFound))
        fake.outcome = .joins(addressAfterPolls: 1)
        follow(m) { m.state == .joined }
        XCTAssertEqual(m.state, .joined)
        XCTAssertEqual(m.snapshot?.ipAddress, "192.0.2.10")
    }

    func testFollowingLeavesAQuestionOpen() {
        fake.deviceToken = Data(repeating: 1, count: 8)
        let m = makeModel()
        m.enableControl(); finish(m)
        XCTAssertEqual(m.state, .needsTokenReplaceConfirmation)
        let reads = fake.reads
        follow(m) { self.fake.reads > reads }
        XCTAssertEqual(m.state, .needsTokenReplaceConfirmation)
    }

    private func follow(_ m: WiFiAdoption, until done: () -> Bool) {
        for _ in 0..<20 where !done() {
            m.followConnecting()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
    }

    func testBlankPasswordOnAnotherNetworkJoinsItAsOpen() {
        let m = makeModel()
        m.join(ssid: "ExampleNet", passphrase: newPassphrase()); finish(m)
        XCTAssertFalse(fake.storedKey.isEmpty)
        m.join(ssid: "OpenNet", passphrase: ""); finish(m)
        XCTAssertEqual(m.state, .joined)
        XCTAssertEqual(fake.sets(of: VC.RADIO.WIFI_COMMIT).last?.data, Data([1]))
        XCTAssertTrue(fake.storedKey.isEmpty, "The old network's key was kept for the new one")
    }

    func testBlankPasswordOnTheStoredNetworkKeepsItsKey() {
        let m = makeModel()
        let pass = newPassphrase()
        m.join(ssid: "ExampleNet", passphrase: pass); finish(m)
        m.join(ssid: "ExampleNet", passphrase: ""); finish(m)
        XCTAssertEqual(m.state, .joined)
        XCTAssertEqual(fake.sets(of: VC.RADIO.WIFI_COMMIT).last?.data, Data([0]))
        XCTAssertEqual(fake.storedKey, Data(pass.utf8))
    }

    func testOtherJoinFailure() {
        fake.outcome = .fails(reason: 8)
        let m = makeModel()
        m.join(ssid: "ExampleNet", passphrase: newPassphrase()); finish(m)
        XCTAssertEqual(m.state, .failed(.joinFailed(.badConfig)))
    }

    func testJoinedButNoAddress() {
        fake.outcome = .joins(addressAfterPolls: nil)
        let m = makeModel()
        m.join(ssid: "ExampleNet", passphrase: newPassphrase()); finish(m)
        XCTAssertEqual(m.state, .failed(.noAddress))
    }

    func testInvalidInputWritesNothing() {
        let m = makeModel()
        m.join(ssid: "", passphrase: newPassphrase()); finish(m)
        XCTAssertEqual(m.state, .failed(.invalidSSID))
        m.join(ssid: "ExampleNet", passphrase: "short", security: .wpa2); finish(m)
        XCTAssertEqual(m.state, .failed(.invalidPassphrase))
        m.join(ssid: "ExampleNet", passphrase: "", security: .wpa3); finish(m)
        XCTAssertEqual(m.state, .failed(.invalidPassphrase))
        m.enableControl(port: 80); finish(m)
        XCTAssertEqual(m.state, .failed(.invalidPort))
        XCTAssertTrue(fake.sets.isEmpty)
    }

    func testOpenNetworkSendsNoPassphrase() {
        let m = makeModel()
        m.join(ssid: "ExampleNet", passphrase: "ignored-for-open", security: .open); finish(m)
        XCTAssertEqual(m.state, .joined)
        XCTAssertTrue(fake.sets(of: VC.RADIO.WIFI_PASSPHRASE).isEmpty)
        XCTAssertEqual(fake.sets(of: VC.RADIO.WIFI_COMMIT).first?.data, Data([1]))
    }

    // MARK: Radio and transport

    func testRadioAbsentFromPageList() {
        fake.radioPresent = false
        let m = makeModel()
        m.refresh(); finish(m)
        XCTAssertEqual(m.state, .radioAbsent)
        m.join(ssid: "ExampleNet", passphrase: newPassphrase()); finish(m)
        XCTAssertEqual(m.state, .failed(.radioAbsent))
        XCTAssertTrue(fake.sets.isEmpty)
    }

    func testRadioAbsentFromUnknownResult() {
        fake.radioPresent = false
        fake.pageListKnown = false
        let m = makeModel()
        m.refresh(); finish(m)
        XCTAssertEqual(m.state, .radioAbsent)
    }

    func testNotOverUSBRefusesEveryChangeButStillReads() {
        let m = makeModel(usb: false)
        m.refresh(); finish(m)
        guard case .ready = m.state else { return XCTFail("refresh is GETs only: \(m.state)") }
        let readsAfterRefresh = fake.reads
        m.join(ssid: "ExampleNet", passphrase: newPassphrase()); finish(m)
        XCTAssertEqual(m.state, .failed(.notOverUSB))
        m.enableControl(); finish(m)
        m.disableControl(); finish(m)
        m.forgetNetwork(); finish(m)
        m.regenerateToken(); finish(m)
        XCTAssertEqual(m.state, .failed(.notOverUSB))
        XCTAssertEqual(fake.reads, readsAfterRefresh)
        XCTAssertTrue(fake.sets.isEmpty)
        XCTAssertFalse(tokens.hasToken(forSerial: serial))
    }

    // MARK: Token

    func testTokenFromAnotherMacNeedsConfirmation() throws {
        fake.deviceToken = Data([1, 2, 3, 4, 5, 6, 7, 8])
        fake.ctrlBits = 1
        let m = makeModel()
        m.refresh(); finish(m)
        guard case .ready(let snap) = m.state else { return XCTFail("\(m.state)") }
        XCTAssertEqual(snap.tokenState, .setByAnotherMac)

        m.enableControl(); finish(m)
        XCTAssertEqual(m.state, .needsTokenReplaceConfirmation)
        XCTAssertTrue(fake.sets.isEmpty)
        XCTAssertFalse(tokens.hasToken(forSerial: serial))

        m.confirmReplaceToken(); finish(m)
        XCTAssertEqual(m.state, .controlOn)
        let sent = try XCTUnwrap(fake.sets(of: VC.RADIO.CTRL_TOKEN).first)
        XCTAssertEqual(sent.data, tokens.token(forSerial: serial))
        XCTAssertNotEqual(sent.data, Data([1, 2, 3, 4, 5, 6, 7, 8]))
    }

    func testDecliningTheReplaceWritesNothing() {
        fake.deviceToken = Data([1, 2, 3, 4, 5, 6, 7, 8])
        let m = makeModel()
        m.enableControl(); finish(m)
        XCTAssertEqual(m.state, .needsTokenReplaceConfirmation)
        m.declineReplaceToken()
        XCTAssertEqual(m.state, .failed(.tokenUnknownHere))
        XCTAssertTrue(fake.sets.isEmpty)
    }

    func testFailedTokenWriteRestoresTheKeychain() {
        let previous = tokens.makeToken()
        tokens.store(previous, forSerial: serial)
        fake.setScript[VC.RADIO.CTRL_TOKEN.id] = [.vcState]
        let m = makeModel()
        m.enableControl(); finish(m)
        XCTAssertEqual(m.state, .failed(.deviceRefused(.vcState)))
        XCTAssertEqual(tokens.token(forSerial: serial), previous)
        XCTAssertTrue(fake.sets(of: VC.RADIO.CTRL_CONFIG).isEmpty)
        XCTAssertNil(records.record(forSerial: serial))
    }

    func testFailedTokenWriteWithNoPreviousTokenLeavesNone() {
        fake.setScript[VC.RADIO.CTRL_TOKEN.id] = [.vcValue]
        let m = makeModel()
        m.enableControl(); finish(m)
        XCTAssertEqual(m.state, .failed(.deviceRefused(.vcValue)))
        XCTAssertFalse(tokens.hasToken(forSerial: serial))
    }

    func testBusyTokenWriteIsRetried() {
        fake.setScript[VC.RADIO.CTRL_TOKEN.id] = Array(repeating: .vcBusy, count: 6)
        let m = makeModel()
        m.enableControl(); finish(m)
        XCTAssertEqual(m.state, .controlOn)
        let writes = fake.sets(of: VC.RADIO.CTRL_TOKEN)
        XCTAssertEqual(writes.count, 7)
        XCTAssertEqual(Set(writes.map { $0.data }).count, 1, "every resend carries the same token")
        XCTAssertEqual(writes.last?.data, tokens.token(forSerial: serial))
    }

    func testRegenerateReplacesTheTokenAndKeepsThePort() {
        let m = makeModel()
        m.enableControl(port: 50000); finish(m)
        let first = tokens.token(forSerial: serial)
        m.regenerateToken(); finish(m)
        XCTAssertEqual(m.state, .controlOn)
        XCTAssertNotEqual(tokens.token(forSerial: serial), first)
        XCTAssertEqual(fake.sets(of: VC.RADIO.CTRL_TOKEN).last?.data, tokens.token(forSerial: serial))
        XCTAssertEqual(fake.sets(of: VC.RADIO.CTRL_CONFIG).last?.data, Data([1, 0, 0x50, 0xC3]))
    }

    /// The Wi-Fi and Bluetooth links hold the old token until they are told.
    func testEveryAcceptedTokenIsAnnounced() {
        var announced: [String] = []
        NotificationCenter.default.publisher(for: .wifiTokenChanged)
            .sink { announced.append($0.object as? String ?? "?") }.store(in: &bag)
        let m = makeModel()
        m.enableControl(); finish(m)
        m.regenerateToken(); finish(m)
        XCTAssertEqual(announced, [serial, serial])
        fake.ctrlBits = RadioReplies.bleBit
        m.regenerateToken(); finish(m)
        XCTAssertEqual(announced.count, 3, "with only Bluetooth control on too")
        fake.setScript[VC.RADIO.CTRL_TOKEN.id] = [.vcState]
        m.regenerateToken(); finish(m)
        XCTAssertEqual(announced.count, 3, "a refused token changes nothing")
    }

    func testANewTokenWithOnlyBluetoothControlLeavesWiFiControlOff() {
        fake.ctrlBits = RadioReplies.bleBit
        let m = makeModel()
        m.regenerateToken(); finish(m)
        guard case .ready = m.state else { return XCTFail("\(m.state)") }
        XCTAssertEqual(fake.ctrlBits, RadioReplies.bleBit)
        XCTAssertTrue(fake.sets(of: VC.RADIO.CTRL_CONFIG).isEmpty)
        XCTAssertNotNil(tokens.token(forSerial: serial))
        XCTAssertEqual(fake.sets(of: VC.RADIO.CTRL_TOKEN).last?.data, tokens.token(forSerial: serial))
    }

    func testRefreshUpdatesTheRecordedMAC() {
        records.save(WiFiDeviceRecord(serial: serial, mac: "02:00:00:00:00:02", port: WiFiTuning.defaultPort,
                                      lastHost: nil, adoptedAt: Date()))
        let m = makeModel()
        m.refresh(); finish(m)
        XCTAssertEqual(records.record(forSerial: serial)?.mac, "02:00:00:00:00:01")
        XCTAssertNil(records.record(forMAC: "02:00:00:00:00:02"))
    }

    // MARK: Resets (WIFI_FORGET scopes 1 and 2)

    /// Adopted with control on, a network joined and two devices paired.
    private func adoptedModel() -> WiFiAdoption {
        fake.bonds = 2
        fake.btConfig = 0x07
        let m = makeModel()
        m.join(ssid: "ExampleNet", passphrase: newPassphrase()); finish(m)
        m.enableControl(); finish(m)
        XCTAssertEqual(m.state, .controlOn)
        XCTAssertTrue(tokens.hasToken(forSerial: serial))
        XCTAssertNotNil(records.record(forSerial: serial))
        return m
    }

    func testResetWritesNothingUntilConfirmed() {
        let m = adoptedModel()
        let before = fake.sets.count
        for reset in [WirelessReset.bluetoothPairings, .everything] {
            m.requestReset(reset)
            XCTAssertEqual(m.pendingReset, reset)
            finish(m)
            XCTAssertEqual(fake.sets.count, before)
            m.cancelReset()
            XCTAssertNil(m.pendingReset)
            m.confirmReset(); finish(m)
            XCTAssertEqual(fake.sets.count, before, "confirm after cancel must not write")
        }
        XCTAssertTrue(fake.sets(of: VC.RADIO.WIFI_FORGET).isEmpty)
    }

    func testForgetPairingsClearsOnlyPairings() throws {
        let m = adoptedModel()
        let token = tokens.token(forSerial: serial)
        m.requestReset(.bluetoothPairings)
        m.confirmReset(); finish(m)
        XCTAssertTrue(states.contains(.forgettingPairings))
        XCTAssertEqual(fake.sets(of: VC.RADIO.WIFI_FORGET).map { $0.data }, [Data([2])])
        guard case .ready(let snap) = m.state else { return XCTFail("\(m.state)") }
        XCTAssertEqual(fake.bonds, 0)
        XCTAssertEqual(fake.btConfig, 0x07, "Bluetooth config stays")
        XCTAssertEqual(snap.ssid, "ExampleNet")
        XCTAssertTrue(snap.controlEnabled)
        XCTAssertEqual(snap.tokenState, .setOnThisMac)
        XCTAssertEqual(tokens.token(forSerial: serial), token)
        XCTAssertNotNil(records.record(forSerial: serial))
    }

    func testResetClearsEverythingAndDropsTheTokenAndRecord() {
        let m = adoptedModel()
        m.requestReset(.everything)
        m.confirmReset(); finish(m)
        XCTAssertTrue(states.contains(.resettingWireless))
        XCTAssertEqual(fake.sets(of: VC.RADIO.WIFI_FORGET).map { $0.data }, [Data([1])])
        guard case .ready(let snap) = m.state else { return XCTFail("\(m.state)") }
        XCTAssertNil(snap.ssid)
        XCTAssertFalse(snap.controlEnabled)
        XCTAssertEqual(snap.tokenState, .notSet)
        XCTAssertEqual(fake.bonds, 0)
        XCTAssertEqual(fake.btConfig, 0)
        XCTAssertFalse(tokens.hasToken(forSerial: serial))
        XCTAssertNil(records.record(forSerial: serial))
    }

    func testResetsAreRefusedOffUSB() {
        let m = makeModel(usb: false)
        for reset in [WirelessReset.bluetoothPairings, .everything] {
            m.requestReset(reset)
            XCTAssertNil(m.pendingReset)
            XCTAssertEqual(m.state, .failed(.notOverUSB))
            m.confirmReset(); finish(m)
        }
        XCTAssertTrue(fake.sets.isEmpty)
    }

    func testBusyForgetIsRetriedThenRefusedWithItsReason() {
        let m = adoptedModel()
        fake.setScript[VC.RADIO.WIFI_FORGET.id] = Array(repeating: .vcBusy, count: 3)
        m.requestReset(.bluetoothPairings); m.confirmReset(); finish(m)
        guard case .ready = m.state else { return XCTFail("\(m.state)") }
        XCTAssertEqual(fake.sets(of: VC.RADIO.WIFI_FORGET).count, 4)

        fake.bonds = 1
        fake.setScript[VC.RADIO.WIFI_FORGET.id] = Array(repeating: .vcBusy, count: 500)
        m.requestReset(.bluetoothPairings); m.confirmReset(); finish(m)
        XCTAssertEqual(m.state, .failed(.deviceRefused(.vcBusy)))
        XCTAssertEqual(fake.bonds, 1)
    }

    func testRefusedResetKeepsTheToken() {
        let m = adoptedModel()
        fake.setScript[VC.RADIO.WIFI_FORGET.id] = [.vcState]
        m.requestReset(.everything); m.confirmReset(); finish(m)
        XCTAssertEqual(m.state, .failed(.deviceRefused(.vcState)))
        XCTAssertTrue(tokens.hasToken(forSerial: serial), "nothing was queued, so the device still holds it")
        XCTAssertNotNil(records.record(forSerial: serial))
    }

    func testWriteStillPendingAtTheDeadline() {
        let m = adoptedModel()
        fake.writeNeverLands = true
        m.requestReset(.everything); m.confirmReset(); finish(m)
        XCTAssertEqual(m.state, .failed(.stillSaving))
        XCTAssertFalse(tokens.hasToken(forSerial: serial), "accepted means queued: the token goes anyway")
        XCTAssertNil(records.record(forSerial: serial))
    }

    func testUnpluggedMidReset() {
        let m = adoptedModel()
        fake.unplugAfterSets = 1
        m.requestReset(.everything); m.confirmReset(); finish(m)
        XCTAssertEqual(m.state, .failed(.disconnected))
        XCTAssertFalse(tokens.hasToken(forSerial: serial))

        fake = FakeRadioDevice()
        fake.bonds = 1
        fake.unplugAfterSets = 0
        let n = makeModel()
        n.requestReset(.bluetoothPairings); n.confirmReset(); finish(n)
        XCTAssertEqual(n.state, .failed(.disconnected))
    }

    func testForgetPairingsAvailability() {
        XCTAssertFalse(BluetoothInputSection.canForgetPairings(bonds: 0, locked: false))
        XCTAssertTrue(BluetoothInputSection.canForgetPairings(bonds: 1, locked: false))
        XCTAssertFalse(BluetoothInputSection.canForgetPairings(bonds: 3, locked: true))
        XCTAssertEqual(BluetoothInputSection.pairedText(0), "No devices paired")
        XCTAssertEqual(BluetoothInputSection.pairedText(1), "1 device paired")
        XCTAssertEqual(BluetoothInputSection.pairedText(3), "3 devices paired")
        for reset in [WirelessReset.bluetoothPairings, .everything] {
            let c = WirelessSettingsView.confirmation(reset)
            XCTAssertFalse((c.title + c.message + c.action).contains("\u{2014}"))
        }
        XCTAssertTrue(WirelessSettingsView.confirmation(.everything).message.contains("Wi-Fi control"))
        XCTAssertTrue(WirelessSettingsView.confirmation(.bluetoothPairings).message.contains("disconnected"))
    }

    // MARK: Records and wording

    func testRecordsLookupAndRemove() {
        records.save(WiFiDeviceRecord(serial: serial, mac: "02:00:00:00:00:0A", port: 50000,
                                      lastHost: "192.0.2.20", adoptedAt: Date()))
        XCTAssertEqual(records.record(forMAC: "02:00:00:00:00:0a")?.serial, serial)
        XCTAssertEqual(records.record(forSerial: serial)?.mac, "02:00:00:00:00:0a")
        let reloaded = WiFiDeviceRecords(defaults: defaults)
        XCTAssertEqual(reloaded.record(forSerial: serial)?.port, 50000)
        records.remove(serial: serial)
        XCTAssertNil(records.record(forSerial: serial))
        XCTAssertTrue(records.all.isEmpty)
    }

    // MARK: Country (read-only)

    func testCountryInUseIsReadAndNeverWritten() {
        let m = makeModel()
        m.refresh(); finish(m)
        XCTAssertEqual(m.snapshot?.country, RadioReplies.WiFiCountry(inUse: "DE", refused: false))
        m.join(ssid: "ExampleNet", passphrase: newPassphrase(), security: .wpa2); finish(m)
        XCTAssertEqual(m.state, .joined)
        XCTAssertTrue(fake.sets(of: VC.RADIO.WIFI_COUNTRY).isEmpty)
    }

    func testRefusedCountryIsReported() {
        fake.countryInUse = Array("XX".utf8)
        fake.countryRefused = true
        let m = makeModel()
        m.refresh(); finish(m)
        XCTAssertEqual(m.snapshot?.country, RadioReplies.WiFiCountry(inUse: "XX", refused: true))
        XCTAssertEqual(WirelessSettingsView.countryText(m.snapshot!.country!), "Worldwide (XX)")
    }

    func testCountryGetRefusalOnlyHidesTheLine() {
        fake.countryAnswers = false
        let m = makeModel()
        m.refresh(); finish(m)
        guard case .ready(let snap) = m.state else { return XCTFail("\(m.state)") }
        XCTAssertNil(snap.country)
    }

    func testCountryReplyDecode() {
        XCTAssertNil(RadioReplies.wifiCountry(Data([0x47, 0x42, 0x44, 0x45, 0])))
        XCTAssertNil(RadioReplies.wifiCountry(Data([0, 0, 0, 0, 0, 0])))
        XCTAssertEqual(RadioReplies.wifiCountry(Data([0, 0, 0x44, 0x45, 0x02, 0])),
                       RadioReplies.WiFiCountry(inUse: "DE", refused: false))
    }

    func testErrorMessagesArePlain() {
        let all: [WiFiAdoptionError] = [.wrongPassphrase, .networkNotFound, .noAddress, .joinFailed(.ioctl),
                                        .radioAbsent, .tokenUnknownHere, .deviceRefused(.vcState), .timedOut,
                                        .notOverUSB, .invalidSSID, .invalidPassphrase,
                                        .invalidPort, .keychainUnavailable, .disconnected, .stillSaving]
        for e in all {
            XCTAssertFalse(e.userMessage.isEmpty)
            XCTAssertFalse(e.userMessage.contains("\u{2014}"), "\(e)")
        }
    }
}
