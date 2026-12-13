//
//  WirelessSettingsSnapshotTests.swift
//  DSPi ConsoleTests
//
//  Renders Settings > Wireless and the Bluetooth section of Settings > Inputs,
//  dark, at the Settings detail pane width, against an in-process fake RADIO
//  page.  No USB, no network.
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
    /// A BT_CONFIG write the device holds but has not stored yet (GET flags bit 0, byte 2).
    var btQueued: UInt8?
    var btFlags: UInt8 = 0
    var btBonds: UInt8 = 0
    /// BT_AUDIO_STATUS from 168: Bluetooth is the input source, playing at `btRate`.
    var btSelected = false, btPlaying = false
    var btRate: UInt32 = 0
    /// As the firmware: the sink cannot go off while Bluetooth is the source.
    var btIsSource = false
    /// Statuses for the next WIFI_FORGET SETs, in order, instead of applying one.
    var forgetScript: [LinkStatus] = []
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
                | (ctrlBits & 5 == 5 && state == 3 ? 8 : 0)
                | (ctrlBits & 2 != 0 ? 0x10 : 0)
            out[4] = UInt8(truncatingIfNeeded: WiFiTuning.defaultPort)
            out[5] = UInt8(truncatingIfNeeded: WiFiTuning.defaultPort >> 8)
        case VC.RADIO.BT_CONFIG.id:
            out[0] = btConfig
            if let q = btQueued, out.count >= 3 { out[1] = 0x01; out[2] = q }
        case VC.RADIO.BT_AUDIO_STATUS.id:
            out[0] = btFlags; out[25] = btBonds
            if btSelected, out.count >= 232 {
                out[169] = 0x01 | (btPlaying ? 0x02 : 0)
                for i in 0..<4 { out[228 + i] = UInt8(truncatingIfNeeded: btRate >> (8 * i)) }
            }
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
        case VC.RADIO.BT_CONFIG.id:
            if btIsSource && b[0] & 0x01 == 0 { lock.unlock(); completion(.vcState); return }
            btConfig = b[0]; btQueued = nil
        case VC.RADIO.WIFI_FORGET.id:
            if !forgetScript.isEmpty {
                let st = forgetScript.removeFirst()
                lock.unlock(); completion(st); return
            }
            switch b[0] {
            case 0: ssid = []; state = 0
            case 1: ssid = []; state = 0; ip = nil; ctrlBits = 0x04; deviceToken = false; btConfig = 0; btBonds = 0
            case 2: btBonds = 0
            default: lock.unlock(); completion(.vcValue); return
            }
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
    private var bleRecords: BLEDeviceRecords!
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
        bleRecords = BLEDeviceRecords(defaults: UserDefaults(suiteName: defaultsSuite)!)
        radio = SnapshotRadio()
    }

    override func tearDown() {
        tokens.removeToken(forSerial: serial)
        UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite)
        super.tearDown()
    }

    // MARK: Helpers

    private func model(usb: Bool = true, timing: WiFiAdoptionTiming? = nil) -> WiFiAdoption {
        WiFiAdoption(transport: radio, isLocalUSB: { usb }, tokens: tokens, records: records,
                     bleRecords: bleRecords, timing: timing ?? fast)
    }

    private func switches(usb: Bool = true, autoSwitchFirmware: Bool = false) -> WirelessSwitches {
        let s = WirelessSwitches(transport: radio, canWrite: { usb }, autoSwitchFirmware: { autoSwitchFirmware })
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

    /// `fullHeight` renders the whole page unscrolled, for states below the fold.
    private func render(_ m: WiFiAdoption, _ s: WirelessSwitches, _ name: String,
                        readOnly: String? = nil, host: String? = nil, fullHeight: Bool = false) {
        DarkSnapshot.write(WirelessSettingsView(adoption: m, switches: s, readOnlyReason: readOnly, wifiHost: host),
                           name: "wireless_\(name)",
                           size: fullHeight ? CGSize(width: pane.width, height: 1300) : pane)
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

    // MARK: Pairings and resets

    private func pairedRadio(bonds: UInt8, connected: Bool = false) {
        joinedRadio()
        radio.ctrlBits = 1
        radio.btConfig = 0x07; radio.btFlags = 0x01 | (connected ? 0x08 : 0); radio.btBonds = bonds
    }

    /// Settings > Inputs with the shared models' Bluetooth section, on the real page.
    private func renderInputs(_ m: WiFiAdoption, _ s: WirelessSwitches, _ name: String, readOnly: Bool = false,
                              isInputSource: Bool = false) {
        let vm = AppState.shared.viewModel
        let supported = vm.inputSourceSupported
        vm.inputSourceSupported = true
        defer { vm.inputSourceSupported = supported }
        let section = BluetoothInputSection(adoption: m, switches: s, readOnly: readOnly, isInputSource: isInputSource)
        DarkSnapshot.write(HardwareSettingsTab(section: .spdif, bluetoothOverride: section),
                           name: "inputs_\(name)", size: CGSize(width: pane.width, height: 1500))
    }

    func testPairings() {
        for (bonds, connected) in [(UInt8(0), false), (1, true), (3, false)] {
            pairedRadio(bonds: bonds, connected: connected)
            let m = model()
            let s = switches()
            spin(until: { s.bluetoothLive.bonds == Int(bonds) && s.bluetooth != nil })
            XCTAssertEqual(s.bluetoothLive.bonds, Int(bonds))
            renderInputs(m, s, "bluetooth_pairings_\(bonds)")
        }
    }

    func testBluetoothHeldElsewhere() {
        pairedRadio(bonds: 1)
        radio.btFlags = 0x01 | 0x40
        let s = switches()
        spin(until: { s.bluetoothLive.memoryHeldElsewhere })
        renderInputs(model(), s, "bluetooth_held_elsewhere")
    }

    func testForgetPairingsLands() {
        pairedRadio(bonds: 3)
        let m = model()
        m.refresh(); finish(m)
        let s = switches()
        s.follow(m)
        spin(until: { s.bluetoothLive.bonds == 3 })
        m.requestReset(.bluetoothPairings); m.confirmReset(); finish(m)
        spin(until: { s.bluetoothLive.bonds == 0 })
        XCTAssertEqual(s.bluetoothLive.bonds, 0, "the shared switches re-read without the page asking")
        XCTAssertNotNil(m.snapshot?.ssid, "the network stays")
        renderInputs(m, s, "bluetooth_pairings_forgotten")
    }

    /// A reset started on the Wireless page shows on the Inputs page through the shared switches.
    func testWirelessResetReachesInputsPage() {
        pairedRadio(bonds: 2)
        let m = model()
        m.refresh(); finish(m)
        let s = switches()
        s.follow(m)
        spin(until: { s.bluetooth?.sink == true && s.bluetoothLive.bonds == 2 })
        m.requestReset(.everything); m.confirmReset(); finish(m)
        spin(until: { s.bluetooth?.sink == false && s.bluetoothLive.bonds == 0 })
        XCTAssertEqual(s.bluetooth?.sink, false)
        XCTAssertEqual(s.bluetoothLive.bonds, 0)
        renderInputs(m, s, "bluetooth_after_wireless_reset")
    }

    // MARK: Unapplied edits

    private func editedSwitches(_ change: (inout WirelessSwitches.Bluetooth) -> Void) -> (WirelessSwitches, WirelessSwitches.Bluetooth) {
        let s = switches()
        spin(until: { s.bluetooth != nil })
        var edit = s.bluetoothDraft
        change(&edit)
        s.editBluetooth(edit)
        XCTAssertTrue(s.bluetoothDirty)
        return (s, edit)
    }

    /// The stored value changing underneath (another console, the page re-appearing) keeps the edits.
    func testRefreshKeepsUnappliedEdits() {
        pairedRadio(bonds: 1)
        let (s, edit) = editedSwitches { $0.discoverable = false }
        radio.btConfig = 0x03   // connectable went off elsewhere; the edit turned discoverable off
        s.refresh()
        spin(until: { s.bluetooth?.raw == 0x03 })
        XCTAssertEqual(s.bluetooth?.raw, 0x03)
        XCTAssertEqual(s.bluetoothDraft, edit, "a refresh never discards dirty edits")
        XCTAssertTrue(s.bluetoothDirty)
        renderInputs(model(), s, "bluetooth_edits_kept")
    }

    func testEditsTheDeviceAlreadyHoldsAreNotDirty() {
        pairedRadio(bonds: 1)
        let (s, edit) = editedSwitches { $0.connectable = false }
        radio.btConfig = edit.raw
        s.refresh()
        spin(until: { s.bluetoothEdits == nil })
        XCTAssertFalse(s.bluetoothDirty)
        XCTAssertEqual(s.bluetoothDraft, edit)
    }

    func testAnotherConnectionDropsEdits() {
        pairedRadio(bonds: 1)
        let (s, _) = editedSwitches { $0.discoverable = false }
        radio.generation = 2
        s.refresh()
        spin(until: { s.bluetoothEdits == nil })
        XCTAssertNil(s.bluetoothEdits)
    }

    func testConfirmedPairingResetReplacesEdits() {
        pairedRadio(bonds: 2)
        let m = model()
        m.refresh(); finish(m)
        let (s, _) = editedSwitches { $0.connectable = false }
        s.follow(m)
        m.requestReset(.bluetoothPairings); m.confirmReset(); finish(m)
        spin(until: { s.bluetoothLive.bonds == 0 && s.bluetoothEdits == nil })
        XCTAssertNil(s.bluetoothEdits)
        XCTAssertEqual(s.bluetoothDraft.raw, 0x07, "the device's state shows")
    }

    func testConfirmedWirelessResetReplacesEdits() {
        pairedRadio(bonds: 2)
        let m = model()
        m.refresh(); finish(m)
        let (s, _) = editedSwitches { $0.discoverable = false }
        s.follow(m)
        m.requestReset(.everything); m.confirmReset(); finish(m)
        spin(until: { s.bluetooth?.sink == false && s.bluetoothEdits == nil })
        XCTAssertNil(s.bluetoothEdits)
        XCTAssertEqual(s.bluetoothDraft.sink, false)
    }

    func testRefusedResetKeepsEdits() {
        pairedRadio(bonds: 2)
        radio.forgetScript = Array(repeating: .vcBusy, count: 500)
        let m = model()
        m.refresh(); finish(m)
        let (s, edit) = editedSwitches { $0.discoverable = false }
        s.follow(m)
        m.requestReset(.bluetoothPairings); m.confirmReset(); finish(m)
        XCTAssertEqual(m.state, .failed(.deviceRefused(.vcBusy)))
        spin(until: { false }, timeout: 0.3)
        XCTAssertEqual(s.bluetoothDraft, edit)
        XCTAssertTrue(s.bluetoothDirty)
    }

    // MARK: Bluetooth as the input source

    func testPlayoutStatusParsed() {
        pairedRadio(bonds: 1, connected: true)
        radio.btSelected = true; radio.btPlaying = true; radio.btRate = 44100
        let s = switches()
        spin(until: { s.bluetoothLive.isInputSource })
        XCTAssertTrue(s.bluetoothLive.playing)
        XCTAssertEqual(s.bluetoothLive.rateHz, 44100)
        XCTAssertEqual(BluetoothInputSection.statusPill(s.bluetoothLive).word, "Playing")
        XCTAssertEqual(BluetoothInputSection.statusPill(s.bluetoothLive).detail, "Input source, 44.1 kHz")
        var waiting = s.bluetoothLive
        waiting.playing = false
        XCTAssertEqual(BluetoothInputSection.statusPill(waiting).word, "Waiting")
    }

    /// The switch is held on while Bluetooth is the source, with the reason under it.
    func testSinkHeldWhileItIsTheSource() {
        pairedRadio(bonds: 1, connected: true)
        radio.btSelected = true; radio.btPlaying = true; radio.btRate = 44100; radio.btIsSource = true
        let s = switches()
        spin(until: { s.bluetoothLive.isInputSource })
        renderInputs(model(), s, "bluetooth_is_source", isInputSource: true)
    }

    /// A turn-off the device refuses because Bluetooth became the source in between.
    func testTurnOffRefusedWhileSource() {
        pairedRadio(bonds: 1)
        radio.btIsSource = true
        let s = switches()
        spin(until: { s.bluetooth != nil })
        var off = s.bluetoothDraft
        off.sink = false
        var done = false
        s.setBluetooth(off) { done = true }
        spin(until: { done })
        XCTAssertEqual(s.bluetoothError, BluetoothInputSection.inputSourceHoldsMessage)
        XCTAssertEqual(radio.btConfig, 0x07)
    }

    func testBluetoothSectionWithSinkOffAndNoPairingsHasNoPairingRow() {
        joinedRadio()
        let s = switches()
        spin(until: { s.bluetooth != nil })
        renderInputs(model(), s, "bluetooth_off_no_pairings")
    }

    func testBluetoothOverWiFiIsDisabled() {
        pairedRadio(bonds: 2)
        let m = model(usb: false)
        let s = switches(usb: false)
        spin(until: { s.bluetoothLive.bonds == 2 })
        renderInputs(m, s, "bluetooth_over_wifi", readOnly: true)
    }

    func testResetsOverWiFiAreDisabled() {
        pairedRadio(bonds: 2)
        let m = model(usb: false)
        let s = switches(usb: false)
        spin(until: { s.bluetoothLive.bonds == 2 })
        render(m, s, "resets_over_wifi", readOnly: WirelessSettingsView.overWiFiBanner, host: "192.0.2.10", fullHeight: true)
    }

    func testForgetPairingsRefused() {
        pairedRadio(bonds: 2)
        radio.forgetScript = Array(repeating: .vcBusy, count: 500)
        let m = model()
        m.refresh(); finish(m)
        let s = switches()
        spin(until: { s.bluetoothLive.bonds == 2 })
        m.requestReset(.bluetoothPairings); m.confirmReset(); finish(m)
        XCTAssertEqual(m.state, .failed(.deviceRefused(.vcBusy)))
        renderInputs(m, s, "bluetooth_forget_pairings_busy")
        render(m, s, "forget_pairings_busy_not_shown", fullHeight: true)
    }

    /// A board without the radio: the Inputs page has no Bluetooth section.
    func testInputsPageWithoutRadio() {
        XCTAssertFalse(BluetoothInputSection.isSupported(AppState.shared.viewModel))
        let vm = AppState.shared.viewModel
        let supported = vm.inputSourceSupported
        vm.inputSourceSupported = true
        defer { vm.inputSourceSupported = supported }
        // No model publishes here to force a second layout, so give the form longer to fill.
        DarkSnapshot.write(HardwareSettingsTab(section: .spdif), name: "inputs_no_radio",
                           size: CGSize(width: pane.width, height: 1500), settle: 1)
    }

    func testResetLands() {
        pairedRadio(bonds: 2)
        tokens.store(tokens.makeToken(), forSerial: serial)
        radio.deviceToken = true
        let m = model()
        m.refresh(); finish(m)
        m.requestReset(.everything); m.confirmReset(); finish(m)
        guard case .ready(let snap) = m.state else { return XCTFail("\(m.state)") }
        XCTAssertNil(snap.ssid)
        XCTAssertFalse(tokens.hasToken(forSerial: serial))
        let s = switches()
        spin(until: { s.bluetooth != nil })
        render(m, s, "reset_done", fullHeight: true)
    }

    func testConfirmations() {
        for (reset, name) in [(WirelessReset.bluetoothPairings, "confirm_forget_pairings"), (.everything, "confirm_reset")] {
            let c = WirelessSettingsView.confirmation(reset)
            renderAlert(title: c.title, message: c.message, action: c.action, name: name)
        }
        renderAlert(title: WirelessSettingsView.openModeAlertTitle, message: WirelessSettingsView.openModeAlertMessage,
                    action: "Allow", name: "confirm_open_mode")
        let ble = WirelessSettingsView.confirmation(.everything, bluetoothControl: true)
        renderAlert(title: ble.title, message: ble.message, action: ble.action, name: "confirm_reset_bluetooth_control")
        for (wifi, name) in [(false, "confirm_open_mode_bluetooth"), (true, "confirm_open_mode_both")] {
            let c = WirelessSettingsView.openModeCopy(wifi: wifi, bluetooth: true)
            renderAlert(title: c.alertTitle, message: c.alertMessage, action: "Allow", name: name)
        }
    }

    // MARK: Open mode

    private func controlOnRadio(open: Bool) -> WiFiAdoption {
        joinedRadio()
        let m = model()
        m.refresh(); finish(m)
        m.enableControl(); finish(m)
        if open { m.setOpenMode(true); finish(m) }
        return m
    }

    func testOpenModeOff() {
        let m = controlOnRadio(open: false)
        XCTAssertEqual(m.snapshot?.openMode, false)
        render(m, switches(), "open_mode_off")
    }

    func testOpenModeOn() {
        let m = controlOnRadio(open: true)
        XCTAssertEqual(radio.ctrlBits, 0x05)
        XCTAssertEqual(m.snapshot?.openMode, true)
        XCTAssertEqual(m.snapshot?.openModeLive, true)
        render(m, switches(), "open_mode_on")
    }

    /// Another Mac turned open mode on and this Mac holds no token: the token row says it is not needed.
    func testOpenModeOnWithoutTokenHere() {
        joinedRadio()
        radio.ctrlBits = 0x05
        radio.deviceToken = true
        let m = model()
        m.refresh(); finish(m)
        XCTAssertEqual(m.snapshot?.tokenState, .setByAnotherMac)
        render(m, switches(), "open_mode_on_no_token")
    }

    private func renderAlert(title: String, message: String, action: String, name: String) {
        do {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            alert.alertStyle = .warning
            alert.addButton(withTitle: action).hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel")
            let dark = NSAppearance(named: .darkAqua)
            let appAppearance = NSApp.appearance
            NSApp.appearance = dark
            defer { NSApp.appearance = appAppearance }
            alert.window.appearance = dark
            alert.layout()
            // Off screen, but ordered in so the text fields and vibrancy draw.
            alert.window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
            alert.window.orderFront(nil)
            defer { alert.window.orderOut(nil) }
            alert.window.displayIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            guard let view = alert.window.contentView?.superview ?? alert.window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return XCTFail("no alert view") }
            NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
            let png = try? XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try? FileManager.default.createDirectory(at: DarkSnapshot.directory, withIntermediateDirectories: true)
            XCTAssertNoThrow(try png?.write(to: DarkSnapshot.directory.appendingPathComponent("wireless_\(name).png")))
        }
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

    // MARK: BT_CONFIG bits the Console does not own

    private func apply(_ s: WirelessSwitches, _ change: (inout WirelessSwitches.Bluetooth) -> Void) {
        var value = s.bluetoothDraft
        change(&value)
        var done = false
        s.setBluetooth(value) { done = true }
        spin(until: { done })
        s.refresh()
        spin(until: { s.bluetooth?.raw == self.radio.btConfig })
    }

    /// 0x40 stands for a bit a later firmware adds; it and auto switch ride through every toggle.
    func testUnknownAndAutoSwitchBitsSurviveEachToggle() {
        pairedRadio(bonds: 1)
        radio.btConfig = 0x07 | 0x08 | 0x40
        let s = switches(autoSwitchFirmware: true)
        spin(until: { s.bluetooth != nil })
        apply(s) { $0.discoverable = false }
        XCTAssertEqual(radio.btConfig, 0x4D)
        apply(s) { $0.connectable = false }
        XCTAssertEqual(radio.btConfig, 0x49)
        apply(s) { $0.sink = false }
        XCTAssertEqual(radio.btConfig, 0x48)
        apply(s) { $0.sink = true; $0.discoverable = true; $0.connectable = true }
        XCTAssertEqual(radio.btConfig, 0x4F)
    }

    func testAutoSwitchToggleChangesOnlyItsBit() {
        pairedRadio(bonds: 1)
        radio.btConfig = 0x47
        let s = switches(autoSwitchFirmware: true)
        spin(until: { s.bluetooth != nil })
        XCTAssertTrue(s.autoSwitchSupported)
        apply(s) { $0.autoSwitch = true }
        XCTAssertEqual(radio.btConfig, 0x4F)
        apply(s) { $0.autoSwitch = false }
        XCTAssertEqual(radio.btConfig, 0x47)
        renderInputs(model(), s, "bluetooth_auto_switch")
    }

    /// Firmware without the bit refuses it, so it is never sent and the toggle is hidden.
    func testOldFirmwareIsNeverSentAutoSwitch() {
        pairedRadio(bonds: 1)
        radio.btConfig = 0x07
        let s = switches(autoSwitchFirmware: false)
        spin(until: { s.bluetooth != nil })
        XCTAssertFalse(s.autoSwitchSupported)
        apply(s) { $0.autoSwitch = true; $0.discoverable = false }
        XCTAssertEqual(radio.btConfig, 0x05)
        renderInputs(model(), s, "bluetooth_no_auto_switch")
    }

    /// A device already holding the bit knows it, whatever the gate says, so it is kept.
    func testStoredAutoSwitchProvesSupport() {
        pairedRadio(bonds: 1)
        radio.btConfig = 0x0F
        let s = switches(autoSwitchFirmware: false)
        spin(until: { s.bluetooth != nil })
        XCTAssertTrue(s.autoSwitchSupported)
        apply(s) { $0.connectable = false }
        XCTAssertEqual(radio.btConfig, 0x0B)
    }

    /// A write queued but not yet stored is the base for the next one.
    func testRewriteStartsFromTheQueuedConfig() {
        pairedRadio(bonds: 1)
        radio.btConfig = 0x07
        radio.btQueued = 0x0F
        let s = switches(autoSwitchFirmware: true)
        spin(until: { s.bluetooth != nil })
        XCTAssertEqual(s.bluetooth?.raw, 0x0F)
        apply(s) { $0.discoverable = false }
        XCTAssertEqual(radio.btConfig, 0x0D)
    }

    func testReplyParsing() {
        XCTAssertEqual(WirelessSwitches.Bluetooth(reply: Data([0x47, 0, 0x0F, 0]))?.raw, 0x47)
        XCTAssertEqual(WirelessSwitches.Bluetooth(reply: Data([0x07, 0x01, 0x0F, 0]))?.raw, 0x0F)
        XCTAssertEqual(WirelessSwitches.Bluetooth(reply: Data([0x07, 0x02, 0x0F, 0]))?.raw, 0x07, "bond write only")
        XCTAssertEqual(WirelessSwitches.Bluetooth(reply: Data([0x09]))?.raw, 0x09)
        XCTAssertNil(WirelessSwitches.Bluetooth(reply: Data()))
        let b = WirelessSwitches.Bluetooth(raw: 0xC9)
        XCTAssertTrue(b.sink && b.autoSwitch && !b.discoverable && !b.connectable)
        XCTAssertEqual(b.otherBits, 0xC0)
    }

}

// MARK: - Bluetooth control

extension WirelessSettingsSnapshotTests {
    private func renderBLE(_ m: WiFiAdoption, _ name: String, readOnly: String? = nil,
                           overBluetooth: Bool = false, mac: MacBluetoothLine? = nil) {
        DarkSnapshot.write(WirelessSettingsView(adoption: m, switches: switches(usb: readOnly == nil),
                                                readOnlyReason: readOnly, overBluetooth: overBluetooth,
                                                macBluetooth: mac),
                           name: "wireless_\(name)", size: CGSize(width: pane.width, height: 760))
    }

    func testBluetoothControlSwitchIsReadModifyWrite() {
        joinedRadio()
        radio.ctrlBits = 0x05
        let m = model()
        m.refresh(); finish(m)
        XCTAssertEqual(m.snapshot?.bleSupported, true)
        XCTAssertEqual(m.snapshot?.bleEnabled, false)
        m.enableBluetoothControl(); finish(m)
        XCTAssertEqual(radio.ctrlBits, 0x07, "UDP and open mode kept")
        XCTAssertEqual(m.snapshot?.bleLive, true)
        XCTAssertFalse(radio.deviceToken, "open mode needs no token")
        m.disableBluetoothControl(); finish(m)
        XCTAssertEqual(radio.ctrlBits, 0x05)
    }

    func testBluetoothControlMakesATokenOnlyWhenNeeded() {
        joinedRadio()
        let m = model()
        m.refresh(); finish(m)
        m.enableBluetoothControl(); finish(m)
        XCTAssertEqual(radio.ctrlBits, 0x02, "Wi-Fi control stays off")
        XCTAssertTrue(radio.deviceToken)
        XCTAssertTrue(tokens.hasToken(forSerial: serial))
        XCTAssertEqual(m.snapshot?.tokenState, .setOnThisMac)
        renderBLE(m, "bluetooth_only")
    }

    func testBluetoothControlAsksBeforeReplacingAnotherMacsToken() {
        joinedRadio()
        radio.deviceToken = true
        let m = model()
        m.refresh(); finish(m)
        m.enableBluetoothControl(); finish(m)
        XCTAssertEqual(m.state, .needsTokenReplaceConfirmation)
        XCTAssertEqual(radio.ctrlBits, 0, "nothing written before the answer")
        m.confirmReplaceToken(); finish(m)
        XCTAssertEqual(radio.ctrlBits, 0x02)
    }

    func testBluetoothControlNeedsUSB() {
        let m = model(usb: false)
        m.enableBluetoothControl()
        XCTAssertEqual(m.state, .failed(.notOverUSB))
        XCTAssertEqual(radio.ctrlBits, 0)
    }

    func testBothControlsOn() {
        joinedRadio()
        radio.ctrlBits = 0x03
        radio.deviceToken = true
        _ = tokens.store(Data(repeating: 7, count: 8), forSerial: serial)
        let m = model()
        m.refresh(); finish(m)
        renderBLE(m, "bluetooth_and_wifi")
    }

    func testBluetoothSwitchOffUSB() {
        joinedRadio()
        radio.ctrlBits = 0x01
        let m = model(usb: false)
        m.refresh(); finish(m)
        let banner = WirelessSettingsView.notOverUSBBanner(bluetoothControl: m.snapshot?.bleSupported == true)
        XCTAssertEqual(banner, WirelessSettingsView.notOverUSBWirelessBanner)
        renderBLE(m, "bluetooth_off_usb", readOnly: banner)
    }

    func testOffUSBBannerKeepsWiFiWordingWithoutBluetoothControl() {
        XCTAssertEqual(WirelessSettingsView.notOverUSBBanner(bluetoothControl: false),
                       WiFiAdoptionError.notOverUSB.userMessage)
    }

    func testOpenModeCopyFollowsTheLinksThatAreOn() {
        let wifi = WirelessSettingsView.openModeCopy(wifi: true, bluetooth: false)
        XCTAssertEqual(wifi.title, "Allow Any Console on This Network", "Wi-Fi-only copy unchanged")
        XCTAssertEqual(wifi.caption, WirelessSettingsView.openModeCaption)
        XCTAssertEqual(wifi.alertTitle, WirelessSettingsView.openModeAlertTitle)
        XCTAssertEqual(wifi.alertMessage, WirelessSettingsView.openModeAlertMessage)
        let ble = WirelessSettingsView.openModeCopy(wifi: false, bluetooth: true)
        for text in [ble.title, ble.caption, ble.alertTitle, ble.alertMessage] {
            XCTAssertFalse(text.localizedCaseInsensitiveContains("network"), text)
            XCTAssertTrue(text.contains("Bluetooth"), text)
        }
        let both = WirelessSettingsView.openModeCopy(wifi: true, bluetooth: true)
        for text in [both.title, both.caption, both.alertTitle, both.alertMessage] {
            XCTAssertTrue(text.contains("Bluetooth"), text)
        }
        XCTAssertTrue(both.caption.contains("network"))
    }

    func testOpenModeOnBluetoothOnly() {
        joinedRadio()
        radio.ctrlBits = 0x06
        let m = model()
        m.refresh(); finish(m)
        renderBLE(m, "open_mode_bluetooth_only")
    }

    func testOpenModeOnBoth() {
        joinedRadio()
        radio.ctrlBits = 0x07
        let m = model()
        m.refresh(); finish(m)
        renderBLE(m, "open_mode_both")
    }

    func testResetForgetsTheBluetoothRecord() {
        joinedRadio()
        radio.ctrlBits = 0x06
        let m = model()
        m.refresh(); finish(m)
        XCTAssertNotNil(bleRecords.record(forSerial: serial), "seen with BLE control on")
        m.requestReset(.everything); m.confirmReset(); finish(m)
        XCTAssertNil(bleRecords.record(forSerial: serial), "the reset erases the BLE address")
        XCTAssertEqual(radio.ctrlBits, 0x04, "control off, open mode back on")
        renderBLE(m, "reset_bluetooth_control")
    }

    func testOverBluetooth() {
        joinedRadio()
        radio.ctrlBits = 0x07
        let m = model(usb: false)
        m.refresh(); finish(m)
        renderBLE(m, "over_bluetooth", readOnly: WirelessSettingsView.overBluetoothBanner, overBluetooth: true)
    }

    func testMacBluetoothStates() {
        joinedRadio()
        radio.ctrlBits = 0x06
        let m = model()
        m.refresh(); finish(m)
        renderBLE(m, "mac_bluetooth_off", mac: .off)
        renderBLE(m, "mac_bluetooth_denied", mac: .denied)
        renderBLE(m, "mac_bluetooth_unsupported", mac: .unsupported)
    }
}
