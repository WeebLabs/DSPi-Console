//
//  BluetoothSourceTests.swift
//  DSPi ConsoleTests
//
//  Bluetooth as input source 7 (radio builds): where it is listed, when it is
//  offered, and the refusal copy.  An in-process fake board; no USB, no network.
//

import XCTest
import SwiftUI
import Combine
@testable import DSPi_Console

/// INPUT and RADIO.BT_CONFIG from fixed state, answering as firmware cd89c0c does.
private final class SourceFakeBoard: DeviceTransport {
    /// A radio build; without it RADIO commands are absent and source 7 is out of range.
    var radio = true
    var btConfig: UInt8 = 0x07
    var names: [Int: String] = [:]
    private(set) var sourceSets: [UInt8] = []
    private let lock = NSLock()

    var session: LinkSessionID = 1
    var generation: UInt64 = 1
    var isConnected: Bool { false }
    var isConnectedPublisher: AnyPublisher<Bool, Never> { Just(false).eraseToAnyPublisher() }
    var availableDevices: [DSPiDevice] = []
    var availableDevicesPublisher: AnyPublisher<[DSPiDevice], Never> { Just([]).eraseToAnyPublisher() }
    var selectedDevice: DSPiDevice? = nil
    var selectedDevicePublisher: AnyPublisher<DSPiDevice?, Never> { Just(nil).eraseToAnyPublisher() }
    var errorMessage: String? = nil
    var errorMessagePublisher: AnyPublisher<String?, Never> { Just(nil).eraseToAnyPublisher() }
    var deviceProtocol: DeviceProtocolState { .paged(major: 1, minor: 0) }
    var deviceProtocolPublisher: AnyPublisher<DeviceProtocolState, Never> { Just(deviceProtocol).eraseToAnyPublisher() }
    func selectDevice(_ device: DSPiDevice) {}
    func reconnect() {}
    func disconnect() {}
    func markDisconnected() {}
    func sendControlRequest(request: UInt8, value: UInt16, index: UInt16, data: Data) {}
    func addNotificationObserver(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable { AnyCancellable {} }

    func implements(_ command: VendorCommand, set: Bool) -> Bool? {
        command.page == VC.RADIO.BT_CONFIG.page ? radio : nil
    }

    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> {
        let id = (index & 0xFF00) | UInt16(request)
        lock.lock(); defer { lock.unlock() }
        switch id {
        case VC.RADIO.BT_CONFIG.id:
            guard radio else { return .failure(.vcUnknown) }
            return .success(Data([btConfig, 0, 0, 0]))
        case VC.INPUT.SOURCE_NAME.id:
            guard Int(value) <= (radio ? INPUT_SOURCE_BLUETOOTH : INPUT_SOURCE_MAX) else { return .failure(.vcAddress) }
            var out = [UInt8](repeating: 0, count: Int(length))
            for (i, b) in (names[Int(value)] ?? "").utf8.prefix(out.count).enumerated() { out[i] = b }
            return .success(Data(out))
        default:
            return .failure(.vcUnknown)
        }
    }

    func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                           completion: @escaping (LinkStatus) -> Void) {
        let id = (index & 0xFF00) | UInt16(request)
        lock.lock()
        var status = LinkStatus.ok
        if id == VC.INPUT.SOURCE.id, let src = data.first {
            sourceSets.append(src)
            // vc_page_input.c input_source_set: invalid -> VALUE, not selectable -> STATE.
            if Int(src) > (radio ? INPUT_SOURCE_BLUETOOTH : INPUT_SOURCE_MAX) { status = .vcValue }
            else if Int(src) == INPUT_SOURCE_BLUETOOTH, btConfig & 0x01 == 0 { status = .vcState }
        }
        lock.unlock()
        completion(status)
    }
}

@MainActor
final class BluetoothSourceTests: XCTestCase {
    private var board: SourceFakeBoard!
    private var vm: DSPViewModel!

    override func setUp() {
        super.setUp()
        board = SourceFakeBoard()
        vm = DSPViewModel(transport: board)
        vm.inputSourceSupported = true
        vm.inputSource = INPUT_SOURCE_USB
    }

    private func pump(until done: () -> Bool = { false }, timeout: TimeInterval = 2) {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    private func fetch() {
        vm.fetchBluetoothInputConfig()
        pump()
    }

    // MARK: Constants and gating

    func testSourceNumberMatchesFirmware() {
        XCTAssertEqual(INPUT_SOURCE_BLUETOOTH, 7, "audio_input.h INPUT_SOURCE_BLUETOOTH")
        XCTAssertEqual(INPUT_SOURCE_MAX, INPUT_SOURCE_SPDIF4, "the wired range is unchanged")
        XCTAssertLessThan(INPUT_SOURCE_BLUETOOTH, INPUT_SOURCE_NAME_SLOTS, "source 7 has a name slot")
        // Source selection is not wired-only in the firmware's registry.
        let flags = VendorCommandRegistry.info(for: VC.INPUT.SOURCE)?.flags
        XCTAssertEqual(flags?.intersection([.wiredOnly, .usbOnly, .setUsbOnly]), [])
    }

    func testNotListedWithoutTheRadio() {
        board.radio = false
        fetch()
        XCTAssertFalse(vm.bluetoothInputSupported)
        XCTAssertFalse(vm.allInputSources.contains(INPUT_SOURCE_BLUETOOTH))
        XCTAssertFalse(vm.inputSourceOptions.contains(INPUT_SOURCE_BLUETOOTH))
        XCTAssertFalse(vm.inputSourceSelectable(INPUT_SOURCE_BLUETOOTH))
    }

    func testListedLastAndOfferedWhileTheSinkIsOn() {
        fetch()
        XCTAssertTrue(vm.bluetoothInputSupported)
        XCTAssertTrue(vm.bluetoothInputEnabled)
        XCTAssertEqual(vm.allInputSources.last, INPUT_SOURCE_BLUETOOTH)
        XCTAssertEqual(vm.inputSourceOptions.last, INPUT_SOURCE_BLUETOOTH)
        XCTAssertEqual(vm.inputSourceTitle(INPUT_SOURCE_BLUETOOTH), "Bluetooth")
    }

    /// Off, it is hidden like a wired source whose block is off, but still named and still shown while live.
    func testSinkOffHidesItFromThePicker() {
        board.btConfig = 0x06
        fetch()
        XCTAssertTrue(vm.bluetoothInputSupported)
        XCTAssertFalse(vm.bluetoothInputEnabled)
        XCTAssertFalse(vm.inputSourceOptions.contains(INPUT_SOURCE_BLUETOOTH))
        XCTAssertTrue(vm.allInputSources.contains(INPUT_SOURCE_BLUETOOTH), "Source Names lists it")
        vm.inputSource = INPUT_SOURCE_BLUETOOTH
        XCTAssertEqual(vm.inputSourceOptions.last, INPUT_SOURCE_BLUETOOTH)
    }

    func testBluetoothIsStereo() {
        fetch()
        vm.hostConfiguredInputChannels = 8
        vm.inputSource = INPUT_SOURCE_BLUETOOTH
        XCTAssertEqual(vm.effectiveInputChannels, BASE_MATRIX_INPUTS)
    }

    func testStatisticsNamesTheSource() {
        var s = SpdifRxStatus()
        s.inputSource = UInt8(INPUT_SOURCE_BLUETOOTH)
        XCTAssertEqual(s.sourceString, "Bluetooth")
        s.inputSource = UInt8(INPUT_SOURCE_ADAT)
        XCTAssertEqual(s.sourceString, "ADAT")
    }

    // MARK: Names

    func testNamesReadSlotSevenOnRadioBuilds() {
        board.names = [0: "Mac", INPUT_SOURCE_BLUETOOTH: "Phones"]
        vm.fetchInputSourceNames()
        pump(until: { self.vm.inputSourceNamesSupported })
        XCTAssertEqual(vm.inputSourceNames[INPUT_SOURCE_BLUETOOTH], "Phones")
        XCTAssertEqual(vm.inputSourceTitle(INPUT_SOURCE_BLUETOOTH), "Phones")
    }

    func testNamesSkipSlotSevenWithoutTheRadio() {
        board.radio = false
        board.names = [0: "Mac"]
        vm.fetchInputSourceNames()
        pump(until: { self.vm.inputSourceNamesSupported })
        XCTAssertTrue(vm.inputSourceNamesSupported)
        XCTAssertEqual(vm.inputSourceNames[INPUT_SOURCE_BLUETOOTH], "")
    }

    // MARK: Refusals

    func testPickingBluetoothWhileOffExplainsTheFix() {
        fetch()
        board.btConfig = 0x00   // another console turned it off since
        vm.inputSourceNamesSupported = false
        vm.setInputSource(INPUT_SOURCE_BLUETOOTH)
        pump(until: { DeviceRefusal.notice.message == DSPViewModel.bluetoothSourceOffMessage && !self.vm.bluetoothInputEnabled })
        XCTAssertEqual(board.sourceSets, [UInt8(INPUT_SOURCE_BLUETOOTH)])
        XCTAssertEqual(DeviceRefusal.notice.message, "Bluetooth input is off. Turn it on in Settings > Inputs.")
        XCTAssertFalse(vm.bluetoothInputEnabled, "the refusal re-reads the switch")
        XCTAssertEqual(DeviceRefusal.notice.lines, 2, "the recovery step is not truncated")
        // The sidebar's widest column (ContentView: maxWidth 260).
        DarkSnapshot.write(ConnectionStatusIndicator(vm: vm, link: DeviceLinkStatus())
                            .padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: .leading),
                           name: "source_bluetooth_refused_notice", size: CGSize(width: 260, height: 48))
    }

    func testPresetSkipReasons() {
        board.radio = false
        fetch()
        XCTAssertEqual(PresetDocumentApply.bluetoothSourceSkip(INPUT_SOURCE_BLUETOOTH, vm: vm),
                       "Input source Bluetooth (this device has no Bluetooth input)")
        board.radio = true
        board.btConfig = 0
        fetch()
        XCTAssertEqual(PresetDocumentApply.bluetoothSourceSkip(INPUT_SOURCE_BLUETOOTH, vm: vm),
                       "Input source Bluetooth (the Bluetooth input is off; turn it on in Settings > Inputs)")
        board.btConfig = 1
        fetch()
        XCTAssertNil(PresetDocumentApply.bluetoothSourceSkip(INPUT_SOURCE_BLUETOOTH, vm: vm))
        XCTAssertNil(PresetDocumentApply.bluetoothSourceSkip(INPUT_SOURCE_SPDIF, vm: vm))
    }

    // MARK: Picker snapshots

    /// The sidebar row, closed; its menu items are the view model's options, asserted above.
    private func renderPicker(_ name: String) {
        vm.isDeviceConnected = true
        DarkSnapshot.write(InputSourcePicker(vm: vm).padding(.horizontal, 12).padding(.vertical, 6),
                           name: name, size: CGSize(width: 240, height: 34))
    }

    func testPickerOnRadioBuild() {
        fetch()
        vm.inputSource = INPUT_SOURCE_BLUETOOTH
        renderPicker("source_picker_bluetooth_selected")
    }

    func testPickerWithoutRadio() {
        board.radio = false
        fetch()
        renderPicker("source_picker_no_radio")
    }

    /// Settings > Inputs > Source Names with the Bluetooth row.
    func testSourceNamesListBluetooth() {
        let shared = AppState.shared.viewModel
        let saved = (shared.inputSourceSupported, shared.inputSourceNamesSupported, shared.bluetoothInputSupported,
                     shared.i2sInputSupported)
        shared.inputSourceSupported = true
        shared.inputSourceNamesSupported = true
        shared.bluetoothInputSupported = true
        shared.i2sInputSupported = true
        defer {
            (shared.inputSourceSupported, shared.inputSourceNamesSupported, shared.bluetoothInputSupported,
             shared.i2sInputSupported) = saved
        }
        XCTAssertEqual(shared.allInputSources.last, INPUT_SOURCE_BLUETOOTH)
        DarkSnapshot.write(HardwareSettingsTab(section: .spdif), name: "inputs_source_names_bluetooth",
                           size: CGSize(width: 450, height: 1900), settle: 1)
    }
}
