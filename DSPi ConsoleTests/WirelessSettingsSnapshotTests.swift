//
//  WirelessSettingsSnapshotTests.swift
//  DSPi ConsoleTests
//
//  Renders Settings > Wireless in each adoption state, dark, at the Settings
//  detail pane size, against an in-process fake RADIO page.  No USB, no network.
//

import XCTest
import SwiftUI
import Combine
@testable import DSPi_Console

/// A radio build's RADIO page from fixed state; a commit joins or fails per `outcome`.
private final class SnapshotRadio: DeviceTransport {
    enum Outcome { case joins, fails(UInt8), hangs }

    private let lock = NSLock()
    var serial = "0123456789ABCDEF"
    var ssid: [UInt8] = []
    var state: UInt8 = 0, reason: UInt8 = 0
    var wifiEnabled = true
    var ip: [UInt8]? = nil
    var ctrlBits: UInt8 = 0
    var deviceToken = false
    var outcome = Outcome.joins
    var btConfig: UInt8 = 0
    var btFlags: UInt8 = 0
    var btBonds: UInt8 = 0
    private var staged: [UInt8] = []
    private var joins: UInt16 = 0
    private var commitPolls = 0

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

    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> {
        let id = (index & 0xFF00) | UInt16(request)
        lock.lock(); defer { lock.unlock() }
        var out = [UInt8](repeating: 0, count: Int(length))
        switch id {
        case VC.SYS.SERIAL.id:
            for (i, b) in serial.utf8.prefix(out.count).enumerated() { out[i] = b }
        case VC.RADIO.STATUS.id:
            out[12..<18] = [0x02, 0, 0, 0, 0, 0x01]
        case VC.RADIO.WIFI_STATUS.id:
            stepJoin()
            out[0] = state; out[1] = reason; out[2] = 2
            out[3] = wifiEnabled ? 0x02 : 0
            out[4] = UInt8(bitPattern: -58); out[5] = 6
            out[12] = UInt8(truncatingIfNeeded: commitPolls)
            out[14] = UInt8(truncatingIfNeeded: joins)
        case VC.RADIO.WIFI_SSID.id:
            out[0] = UInt8(ssid.count)
            for (i, b) in ssid.enumerated() { out[1 + i] = b }
        case VC.RADIO.NET_STATUS.id:
            if state == 3, let ip { out[1] = 0x03; out[4..<8] = ip[0..<4] }
        case VC.RADIO.CTRL_CONFIG.id:
            out[0] = ctrlBits
            out[1] = (deviceToken ? 1 : 0) | (ctrlBits & 1 != 0 && state == 3 ? 4 : 0)
            out[4] = UInt8(truncatingIfNeeded: WiFiTuning.defaultPort)
            out[5] = UInt8(truncatingIfNeeded: WiFiTuning.defaultPort >> 8)
        case VC.RADIO.BT_CONFIG.id:
            out[0] = btConfig
        case VC.RADIO.BT_AUDIO_STATUS.id:
            out[0] = btFlags; out[25] = btBonds
        default:
            break
        }
        return .success(Data(out))
    }

    func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                           completion: @escaping (LinkStatus) -> Void) {
        let id = (index & 0xFF00) | UInt16(request)
        let b = [UInt8](data)
        lock.lock()
        switch id {
        case VC.RADIO.WIFI_SSID.id: staged = b
        case VC.RADIO.WIFI_COMMIT.id: ssid = staged; state = 2; reason = 0; commitPolls = 1
        case VC.RADIO.CTRL_TOKEN.id: deviceToken = !b.allSatisfy { $0 == 0 }
        case VC.RADIO.CTRL_CONFIG.id: ctrlBits = b[0]
        default: break
        }
        lock.unlock()
        completion(.ok)
    }

    private func stepJoin() {
        guard commitPolls > 0 else { return }
        commitPolls += 1
        guard commitPolls > 3 else { return }
        switch outcome {
        case .joins: if state != 3 { state = 3; joins &+= 1; ip = [192, 0, 2, 10] }
        case .fails(let r): state = 5; reason = r
        case .hangs: state = 2
        }
    }
}

@MainActor
final class WirelessSettingsSnapshotTests: XCTestCase {
    /// The Settings window's detail column (SettingsWindowConfigurator: 665 x 580, sidebar 215).
    private let pane = CGSize(width: 450, height: 580)
    private let serial = "0123456789ABCDEF"
    private var tokens: WiFiTokenStore!
    private var defaultsSuite: String!
    private var records: WiFiDeviceRecords!
    private var radio: SnapshotRadio!

    private let fast = WiFiAdoptionTiming(setTimeout: 2, writeTimeout: 1, writePoll: 0.005,
                                          joinTimeout: 2, joinPoll: 0.005, notFoundAttempts: 3,
                                          addressTimeout: 0.5, addressPoll: 0.01,
                                          liveTimeout: 1, livePoll: 0.005,
                                          busyAttempts: 3, busyInterval: 0.01)

    override func setUp() {
        super.setUp()
        tokens = WiFiTokenStore(service: "com.weeblabs.dspi-console.tests.wireless-snap.\(UUID().uuidString)")
        defaultsSuite = "com.weeblabs.dspi-console.tests.wireless-snap.\(UUID().uuidString)"
        records = WiFiDeviceRecords(defaults: UserDefaults(suiteName: defaultsSuite)!)
        radio = SnapshotRadio()
    }

    override func tearDown() {
        tokens.removeToken(forSerial: serial)
        UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite)
        super.tearDown()
    }

    // MARK: Helpers

    private func model(usb: Bool = true, timing: WiFiAdoptionTiming? = nil) -> WiFiAdoption {
        WiFiAdoption(transport: radio, isLocalUSB: { usb }, tokens: tokens, records: records, timing: timing ?? fast)
    }

    private func switches(usb: Bool = true) -> WirelessSwitches {
        let s = WirelessSwitches(transport: radio, canWrite: { usb })
        s.refresh()
        return s
    }

    private func spin(until done: () -> Bool, timeout: TimeInterval = 8) {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    private func finish(_ m: WiFiAdoption) {
        spin(until: { !m.isWorking })
        XCTAssertFalse(m.isWorking, "action did not finish")
    }

    private func render(_ m: WiFiAdoption, _ s: WirelessSwitches, _ name: String,
                        readOnly: String? = nil, host: String? = nil) {
        DarkSnapshot.write(WirelessSettingsView(adoption: m, switches: s, readOnlyReason: readOnly, wifiHost: host),
                           name: "wireless_\(name)", size: pane)
    }

    private func joinedRadio() {
        radio.ssid = Array("ExampleNet".utf8)
        radio.state = 3
        radio.ip = [192, 0, 2, 10]
    }

    // MARK: States

    func testNotJoined() {
        let m = model()
        m.refresh(); finish(m)
        guard case .ready(let snap) = m.state else { return XCTFail("\(m.state)") }
        XCTAssertNil(snap.ssid)
        render(m, switches(), "not_joined")
    }

    func testJoining() {
        radio.outcome = .hangs
        var slow = fast
        slow.joinTimeout = 4
        let m = model(timing: slow)
        m.refresh(); finish(m)
        m.join(ssid: "ExampleNet", passphrase: "example-passphrase", security: .wpa2)
        spin(until: { m.state == .joining(.connecting) })
        XCTAssertEqual(m.state, .joining(.connecting))
        render(m, switches(), "joining")
        finish(m)
    }

    func testJoined() {
        let m = model()
        m.refresh(); finish(m)
        m.join(ssid: "ExampleNet", passphrase: "example-passphrase", security: .wpa2); finish(m)
        XCTAssertEqual(m.state, .joined)
        render(m, switches(), "joined")
    }

    func testAuthFailed() {
        radio.outcome = .fails(2)
        let m = model()
        m.refresh(); finish(m)
        m.join(ssid: "ExampleNet", passphrase: "example-passphrase", security: .wpa2); finish(m)
        XCTAssertEqual(m.state, .failed(.wrongPassphrase))
        render(m, switches(), "auth_failed")
    }

    func testNetworkNotFound() {
        radio.outcome = .fails(1)
        let m = model()
        m.refresh(); finish(m)
        m.join(ssid: "ExampleNet", passphrase: "example-passphrase", security: .wpa2); finish(m)
        XCTAssertEqual(m.state, .failed(.networkNotFound))
        render(m, switches(), "network_not_found")
    }

    func testControlOff() {
        joinedRadio()
        radio.btConfig = 0x07; radio.btFlags = 0x01; radio.btBonds = 2
        let m = model()
        m.refresh(); finish(m)
        XCTAssertEqual(m.snapshot?.controlEnabled, false)
        render(m, switches(), "control_off")
    }

    func testTokenSetHere() {
        joinedRadio()
        radio.btConfig = 0x07; radio.btFlags = 0x01 | 0x08; radio.btBonds = 2
        let m = model()
        m.refresh(); finish(m)
        m.enableControl(); finish(m)
        XCTAssertEqual(m.state, .controlOn)
        XCTAssertEqual(m.snapshot?.tokenState, .setOnThisMac)
        render(m, switches(), "token_set_here")
    }

    func testTokenSetElsewhere() {
        joinedRadio()
        radio.ctrlBits = 1
        radio.deviceToken = true
        let m = model()
        m.refresh(); finish(m)
        XCTAssertEqual(m.snapshot?.tokenState, .setByAnotherMac)
        render(m, switches(), "token_set_elsewhere")
    }

    func testReadOnlyOverWiFi() {
        joinedRadio()
        radio.btConfig = 0x07; radio.btFlags = 0x01; radio.btBonds = 2
        let m = model(usb: false)
        render(m, switches(usb: false), "read_only_wifi",
               readOnly: WirelessSettingsView.overWiFiBanner, host: "192.0.2.10")
    }

    func testJoinSheet() {
        let m = model()
        DarkSnapshot.write(WirelessJoinSheet(adoption: m, initialSSID: "ExampleNet", canForget: true,
                                             onJoin: { _ in }, onForget: {}),
                           name: "wireless_join_sheet", size: CGSize(width: 400, height: 290))
    }

    /// Control Interfaces as it shows while the device is reached over Wi-Fi.
    func testWiredOnlySettingsPage() {
        let status = AppState.shared.linkStatus
        status.link = .wifi
        defer { status.link = nil }
        DarkSnapshot.write(ControlInterfacesSettingsTab(), name: "wireless_wired_only_control_interfaces", size: pane)
    }
}
