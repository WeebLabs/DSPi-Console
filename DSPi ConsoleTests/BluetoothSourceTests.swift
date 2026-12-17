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

/// INPUT and RADIO.WL_SOURCES from fixed state, answering as firmware 81a5825 does.
private final class SourceFakeBoard: DeviceTransport {
    /// A radio build; without it RADIO commands are absent and source 7 is out of range.
    var radio = true
    var btConfig: UInt8 = 0x07
    /// The AirPlay row: nil on an image without AirPlay (the row reads zero), else its settings.
    var airplay: UInt8?
    /// 0x0B on RP2350 (built, auto switch, an input); RP2040 AirPlay images omit 0x08.
    var airplayCaps: UInt8 = 0x0B
    /// The VBAN row, built where AirPlay is (cfd3650): nil reads zero, as every image before it.
    var vban: UInt8?
    var names: [Int: String] = [:]
    private(set) var sourceSets: [UInt8] = []
    private(set) var nameReads: [Int] = []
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
        command.page == VC.RADIO.WL_SOURCES.page ? radio : nil
    }

    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> {
        let id = (index & 0xFF00) | UInt16(request)
        lock.lock(); defer { lock.unlock() }
        switch id {
        case VC.RADIO.WL_SOURCES.id:
            guard radio else { return .failure(.vcUnknown) }
            return .success(WLSourcesFixture.reply(rows: [.init(inEffect: btConfig),
                                                          airplay.map { .init(inEffect: $0, caps: airplayCaps) } ?? .init(caps: 0),
                                                          vban.map { .init(inEffect: $0, caps: airplayCaps) } ?? .init(caps: 0)]))
        case VC.RADIO.BT_AUDIO_STATUS.id:
            guard radio else { return .failure(.vcUnknown) }
            return .success(Data(count: Int(length)))
        case VC.INPUT.SOURCE_NAME.id:
            // AirPlay (8) has no name slot: the firmware answers VC_ERR_ADDRESS.
            guard Int(value) <= (radio ? INPUT_SOURCE_BLUETOOTH : INPUT_SOURCE_MAX) else { return .failure(.vcAddress) }
            nameReads.append(Int(value))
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
            let last = vban != nil && airplayCaps & 0x08 != 0 ? INPUT_SOURCE_VBAN
                : airplay != nil && airplayCaps & 0x08 != 0 ? INPUT_SOURCE_AIRPLAY
                : radio ? INPUT_SOURCE_BLUETOOTH : INPUT_SOURCE_MAX
            if Int(src) > last { status = .vcValue }
            else if Int(src) == INPUT_SOURCE_BLUETOOTH, btConfig & 0x01 == 0 { status = .vcState }
            else if Int(src) == INPUT_SOURCE_AIRPLAY, (airplay ?? 0) & 0x01 == 0 { status = .vcState }
            else if Int(src) == INPUT_SOURCE_VBAN, (vban ?? 0) & 0x01 == 0 { status = .vcState }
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
        vm.fetchWirelessInputConfig()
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
        XCTAssertEqual(PresetDocumentApply.wirelessSourceSkip(INPUT_SOURCE_BLUETOOTH, vm: vm),
                       "Input source Bluetooth (this device has no Bluetooth input)")
        board.radio = true
        board.btConfig = 0
        fetch()
        XCTAssertEqual(PresetDocumentApply.wirelessSourceSkip(INPUT_SOURCE_BLUETOOTH, vm: vm),
                       "Input source Bluetooth (the Bluetooth input is off; turn it on in Settings > Inputs)")
        board.btConfig = 1
        fetch()
        XCTAssertNil(PresetDocumentApply.wirelessSourceSkip(INPUT_SOURCE_BLUETOOTH, vm: vm))
        XCTAssertNil(PresetDocumentApply.wirelessSourceSkip(INPUT_SOURCE_SPDIF, vm: vm))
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

    // MARK: AirPlay (source 8)

    func testAirPlayNumberMatchesFirmware() {
        XCTAssertEqual(INPUT_SOURCE_AIRPLAY, 8, "audio_input.h INPUT_SOURCE_AIRPLAY")
        XCTAssertFalse(INPUT_SOURCE_AIRPLAY < INPUT_SOURCE_NAME_SLOTS, "input_source_names.h: AirPlay has no name slot")
    }

    func testAirPlayNotListedOnShippingImages() {
        fetch()
        XCTAssertFalse(vm.airplayInputSupported)
        XCTAssertFalse(vm.allInputSources.contains(INPUT_SOURCE_AIRPLAY))
        XCTAssertFalse(vm.inputSourceSelectable(INPUT_SOURCE_AIRPLAY))
    }

    /// Built but not an input on this platform (RP2040): never offered.
    func testAirPlayNotListedWithoutTheInputCapability() {
        board.airplay = 0x01
        board.airplayCaps = 0x03
        fetch()
        XCTAssertFalse(vm.airplayInputSupported)
        XCTAssertFalse(vm.inputSourceOptions.contains(INPUT_SOURCE_AIRPLAY))
    }

    func testAirPlayListedAfterBluetoothWhileOn() {
        board.airplay = 0x01
        fetch()
        XCTAssertTrue(vm.airplayInputSupported)
        XCTAssertTrue(vm.airplayInputEnabled)
        XCTAssertEqual(Array(vm.inputSourceOptions.suffix(2)), [INPUT_SOURCE_BLUETOOTH, INPUT_SOURCE_AIRPLAY])
        XCTAssertEqual(vm.inputSourceTitle(INPUT_SOURCE_AIRPLAY), "AirPlay")
        XCTAssertFalse(vm.nameableInputSources.contains(INPUT_SOURCE_AIRPLAY), "no name slot, so no Source Names row")
        XCTAssertTrue(vm.nameableInputSources.contains(INPUT_SOURCE_BLUETOOTH))
    }

    /// Off, it is presented as Bluetooth is with its sink off: named, not offered, still shown while live.
    func testAirPlayOffHidesItFromThePicker() {
        board.airplay = 0x08
        fetch()
        XCTAssertTrue(vm.airplayInputSupported)
        XCTAssertFalse(vm.airplayInputEnabled)
        XCTAssertFalse(vm.inputSourceOptions.contains(INPUT_SOURCE_AIRPLAY))
        XCTAssertTrue(vm.allInputSources.contains(INPUT_SOURCE_AIRPLAY))
        vm.inputSource = INPUT_SOURCE_AIRPLAY
        XCTAssertEqual(vm.inputSourceOptions.last, INPUT_SOURCE_AIRPLAY)
    }

    func testAirPlayIsStereo() {
        board.airplay = 0x01
        fetch()
        vm.hostConfiguredInputChannels = 8
        vm.inputSource = INPUT_SOURCE_AIRPLAY
        XCTAssertEqual(vm.effectiveInputChannels, BASE_MATRIX_INPUTS)
        var s = SpdifRxStatus()
        s.inputSource = UInt8(INPUT_SOURCE_AIRPLAY)
        XCTAssertEqual(s.sourceString, "AirPlay")
    }

    func testNamesNeverReadSlotEight() {
        board.airplay = 0x01
        fetch()
        vm.fetchInputSourceNames()
        pump(until: { self.vm.inputSourceNamesSupported })
        XCTAssertFalse(board.nameReads.contains(INPUT_SOURCE_AIRPLAY))
        XCTAssertEqual(vm.inputSourceNames.count, INPUT_SOURCE_NAME_SLOTS)
    }

    func testSelectingAirPlaySendsEight() {
        board.airplay = 0x01
        fetch()
        vm.setInputSource(INPUT_SOURCE_AIRPLAY)
        pump(until: { !self.board.sourceSets.isEmpty })
        XCTAssertEqual(board.sourceSets, [8])
        XCTAssertEqual(vm.inputSource, INPUT_SOURCE_AIRPLAY)
    }

    func testPickingAirPlayWhileOffExplainsTheFix() {
        board.airplay = 0x01
        fetch()
        board.airplay = 0x00   // another console turned it off since
        vm.setInputSource(INPUT_SOURCE_AIRPLAY)
        pump(until: { DeviceRefusal.notice.message == DSPViewModel.airplaySourceOffMessage && !self.vm.airplayInputEnabled })
        XCTAssertEqual(DeviceRefusal.notice.message, "AirPlay input is off. Turn it on in Settings > Inputs.")
        XCTAssertFalse(vm.airplayInputEnabled, "the refusal re-reads the switch")
    }

    /// An auto switch and its return arrive as the input_source PARAM_CHANGED; the picker follows.
    func testPickerFollowsTheAutoSwitchAndReturn() {
        board.airplay = 0x09
        fetch()
        vm.inputSource = INPUT_SOURCE_USB
        vm.applyNotifiedParamChange(offset: UInt16(BULK_INPUT_CONFIG_OFFSET), size: 1, payload: Data([UInt8(INPUT_SOURCE_AIRPLAY)]))
        pump()
        XCTAssertEqual(vm.inputSource, INPUT_SOURCE_AIRPLAY)
        XCTAssertEqual(vm.inputSourceOptions.last, INPUT_SOURCE_AIRPLAY)
        vm.applyNotifiedParamChange(offset: UInt16(BULK_INPUT_CONFIG_OFFSET), size: 1, payload: Data([UInt8(INPUT_SOURCE_USB)]))
        pump()
        XCTAssertEqual(vm.inputSource, INPUT_SOURCE_USB)
    }

    func testAirPlayPresetSkipReasons() {
        fetch()
        XCTAssertEqual(PresetDocumentApply.wirelessSourceSkip(INPUT_SOURCE_AIRPLAY, vm: vm),
                       "Input source AirPlay (this device has no AirPlay input)")
        board.airplay = 0x08
        fetch()
        XCTAssertEqual(PresetDocumentApply.wirelessSourceSkip(INPUT_SOURCE_AIRPLAY, vm: vm),
                       "Input source AirPlay (the AirPlay input is off; turn it on in Settings > Inputs)")
        board.airplay = 0x01
        fetch()
        XCTAssertNil(PresetDocumentApply.wirelessSourceSkip(INPUT_SOURCE_AIRPLAY, vm: vm))
    }

    /// A preset that names AirPlay keeps source 8 through a file round trip.
    func testPresetDocumentKeepsAirPlay() throws {
        board.airplay = 0x01
        fetch()
        vm.inputSource = INPUT_SOURCE_AIRPLAY
        let doc = PresetDocument.capture(from: vm)
        let back = try JSONDecoder().decode(PresetDocument.self, from: JSONEncoder().encode(doc))
        XCTAssertEqual(back.global.inputSource, INPUT_SOURCE_AIRPLAY)
    }

    func testPickerWithAirPlaySelected() {
        board.airplay = 0x01
        fetch()
        vm.inputSource = INPUT_SOURCE_AIRPLAY
        renderPicker("source_picker_airplay_selected")
    }

    // MARK: VBAN (source 9)

    func testVbanNumberMatchesFirmware() {
        XCTAssertEqual(INPUT_SOURCE_VBAN, 9, "audio_input.h INPUT_SOURCE_VBAN")
        XCTAssertFalse(INPUT_SOURCE_VBAN < INPUT_SOURCE_NAME_SLOTS, "input_source_names.h: VBAN has no name slot")
        XCTAssertEqual(WiFiInputs.protocolFor(WirelessSources.vban).inputSource, INPUT_SOURCE_VBAN)
    }

    /// Every image before cfd3650 reads the VBAN row as zero: nothing changes there.
    func testVbanNotListedWhereTheRowIsNotBuilt() {
        board.airplay = 0x01
        fetch()
        XCTAssertFalse(vm.vbanInputSupported)
        XCTAssertFalse(vm.allInputSources.contains(INPUT_SOURCE_VBAN))
        XCTAssertEqual(vm.inputSourceOptions.last, INPUT_SOURCE_AIRPLAY)
    }

    func testVbanNotListedWithoutTheInputCapability() {
        board.airplay = 0x01
        board.vban = 0x01
        board.airplayCaps = 0x03
        fetch()
        XCTAssertFalse(vm.vbanInputSupported)
        XCTAssertFalse(vm.inputSourceOptions.contains(INPUT_SOURCE_VBAN))
    }

    func testVbanListedAfterAirPlayWhileOn() {
        board.airplay = 0x01
        board.vban = 0x01
        fetch()
        XCTAssertTrue(vm.vbanInputSupported)
        XCTAssertTrue(vm.vbanInputEnabled)
        XCTAssertEqual(Array(vm.inputSourceOptions.suffix(3)), [INPUT_SOURCE_BLUETOOTH, INPUT_SOURCE_AIRPLAY, INPUT_SOURCE_VBAN])
        XCTAssertEqual(vm.inputSourceTitle(INPUT_SOURCE_VBAN), "VBAN")
        XCTAssertFalse(vm.nameableInputSources.contains(INPUT_SOURCE_VBAN))
    }

    func testVbanOffHidesItFromThePicker() {
        board.vban = 0x08
        fetch()
        XCTAssertFalse(vm.inputSourceOptions.contains(INPUT_SOURCE_VBAN))
        XCTAssertTrue(vm.allInputSources.contains(INPUT_SOURCE_VBAN))
        vm.inputSource = INPUT_SOURCE_VBAN
        XCTAssertEqual(vm.inputSourceOptions.last, INPUT_SOURCE_VBAN, "the live source always shows")
    }

    /// INPUT.SOURCES bit 9 is what the picker follows when the device reports it.
    func testVbanFollowsTheDeviceMasks() {
        vm.deviceInputSourceMasks = InputSourceMasks(valid: 0x0383, selectable: 0x0201)
        XCTAssertEqual(vm.inputSourceOptions, [INPUT_SOURCE_USB, INPUT_SOURCE_VBAN])
        vm.deviceInputSourceMasks = InputSourceMasks(valid: 0x0183, selectable: 0x0101)
        XCTAssertFalse(vm.allInputSources.contains(INPUT_SOURCE_VBAN))
    }

    func testVbanIsStereoAndNamedInStatus() {
        board.vban = 0x01
        fetch()
        vm.hostConfiguredInputChannels = 8
        vm.inputSource = INPUT_SOURCE_VBAN
        XCTAssertEqual(vm.effectiveInputChannels, BASE_MATRIX_INPUTS)
        var s = SpdifRxStatus()
        s.inputSource = UInt8(INPUT_SOURCE_VBAN)
        XCTAssertEqual(s.sourceString, "VBAN")
    }

    func testSelectingVbanSendsNine() {
        board.vban = 0x01
        fetch()
        vm.setInputSource(INPUT_SOURCE_VBAN)
        pump(until: { !self.board.sourceSets.isEmpty })
        XCTAssertEqual(board.sourceSets, [9])
    }

    func testPickingVbanWhileOffExplainsTheFix() {
        board.vban = 0x01
        fetch()
        board.vban = 0x00
        vm.setInputSource(INPUT_SOURCE_VBAN)
        pump(until: { DeviceRefusal.notice.message == DSPViewModel.vbanSourceOffMessage && !self.vm.vbanInputEnabled })
        XCTAssertEqual(DeviceRefusal.notice.message, "VBAN input is off. Turn it on in Settings > Inputs.")
        XCTAssertFalse(vm.vbanInputEnabled)
    }

    func testVbanPresetSkipReasons() throws {
        fetch()
        XCTAssertEqual(PresetDocumentApply.wirelessSourceSkip(INPUT_SOURCE_VBAN, vm: vm),
                       "Input source VBAN (this device has no VBAN input)")
        board.vban = 0x08
        fetch()
        XCTAssertEqual(PresetDocumentApply.wirelessSourceSkip(INPUT_SOURCE_VBAN, vm: vm),
                       "Input source VBAN (the VBAN input is off; turn it on in Settings > Inputs)")
        board.vban = 0x01
        fetch()
        XCTAssertNil(PresetDocumentApply.wirelessSourceSkip(INPUT_SOURCE_VBAN, vm: vm))
        vm.inputSource = INPUT_SOURCE_VBAN
        let back = try JSONDecoder().decode(PresetDocument.self, from: JSONEncoder().encode(PresetDocument.capture(from: vm)))
        XCTAssertEqual(back.global.inputSource, INPUT_SOURCE_VBAN)
    }
}
