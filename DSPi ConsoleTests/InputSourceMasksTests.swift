//
//  InputSourceMasksTests.swift
//  DSPi ConsoleTests
//
//  INPUT.SOURCES: the reply parse, the picker it drives, and the rule-built
//  fallback for firmware without it.  An in-process fake board; no USB.
//

import XCTest
import Combine
@testable import DSPi_Console

/// Answers INPUT.SOURCES from fixed masks, or as firmware without it when `masks` is nil.
private final class MasksFakeBoard: DeviceTransport {
    var masks: InputSourceMasks?
    var reply: Data?
    /// When set, a read signals `entered` and waits for `gate`, to hold it in flight.
    var gate: DispatchSemaphore?
    let entered = DispatchSemaphore(value: 0)
    private(set) var reads = 0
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
        command == VC.INPUT.SOURCES ? (masks != nil || reply != nil) : nil
    }

    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> {
        let id = (index & 0xFF00) | UInt16(request)
        if id == VC.INPUT.SOURCES.id, let gate {
            let answer = masks
            entered.signal()
            gate.wait()
            return .success(Data([UInt8(answer!.valid & 0xFF), UInt8(answer!.valid >> 8),
                                  UInt8(answer!.selectable & 0xFF), UInt8(answer!.selectable >> 8)]))
        }
        lock.lock(); defer { lock.unlock() }
        guard id == VC.INPUT.SOURCES.id else { return .failure(.vcUnknown) }
        reads += 1
        if let reply { return .success(reply) }
        guard let m = masks else { return .failure(.vcUnknown) }
        return .success(Data([UInt8(m.valid & 0xFF), UInt8(m.valid >> 8),
                              UInt8(m.selectable & 0xFF), UInt8(m.selectable >> 8)]))
    }

    func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                           completion: @escaping (LinkStatus) -> Void) { completion(.ok) }
}

@MainActor
final class InputSourceMasksTests: XCTestCase {
    private var board: MasksFakeBoard!
    private var vm: DSPViewModel!

    override func setUp() {
        super.setUp()
        board = MasksFakeBoard()
        vm = DSPViewModel(transport: board)
        vm.inputSourceSupported = true
        vm.inputSource = INPUT_SOURCE_USB
    }

    private func pump(_ seconds: TimeInterval = 0.1) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func fetch() {
        vm.fetchInputSources()
        pump()
    }

    private func bits(_ sources: [Int]) -> UInt16 { sources.reduce(0) { $0 | InputSourceMasks.bit($1) } }

    // MARK: Value type

    func testCommandMatchesFirmware() {
        XCTAssertEqual(VC.INPUT.SOURCES.id, 0x0313)
        XCTAssertEqual(VendorCommandRegistry.info(for: VC.INPUT.SOURCES)?.getLength, .fixed(InputSourceMasks.replyLength))
    }

    func testParsesLittleEndianMasks() {
        let m = InputSourceMasks(reply: Data([0xFF, 0x01, 0x83, 0x00]))
        XCTAssertEqual(m, InputSourceMasks(valid: 0x01FF, selectable: 0x0083))
        XCTAssertTrue(m?.exists(INPUT_SOURCE_AIRPLAY) == true)
        XCTAssertTrue(m?.isSelectable(INPUT_SOURCE_BLUETOOTH) == true)
        XCTAssertFalse(m?.isSelectable(INPUT_SOURCE_I2S) == true)
        XCTAssertFalse(m?.exists(-1) == true)
        XCTAssertFalse(m?.exists(16) == true)
    }

    func testShortReplyIsNoMasks() {
        XCTAssertNil(InputSourceMasks(reply: Data([0xFF, 0x01, 0xFF])))
        board.reply = Data([0xFF, 0x01])
        fetch()
        XCTAssertNil(vm.deviceInputSourceMasks)
    }

    func testAbsentCommandLeavesNoMasks() {
        fetch()
        XCTAssertNil(vm.deviceInputSourceMasks)
        XCTAssertEqual(board.reads, 0, "known absent from SYS.PAGE_COMMANDS, so never read")
        XCTAssertEqual(vm.inputSourceMasks, vm.fallbackInputSourceMasks)
    }

    // MARK: Picker

    /// The masks win over every individual setting the app holds.
    func testMasksDriveThePicker() {
        vm.spdifRxEnabled = true
        vm.i2sInputSupported = true
        vm.i2sInputEnabled = false
        board.masks = InputSourceMasks(
            valid: bits([0, 1, 2, 3, 4, 5, 6, 7]),
            selectable: bits([INPUT_SOURCE_USB, INPUT_SOURCE_I2S, INPUT_SOURCE_SPDIF3, INPUT_SOURCE_BLUETOOTH]))
        vm.platformName = "RP2350"
        fetch()
        XCTAssertNotNil(vm.deviceInputSourceMasks)
        XCTAssertEqual(vm.inputSourceOptions,
                       [INPUT_SOURCE_USB, INPUT_SOURCE_SPDIF3, INPUT_SOURCE_I2S, INPUT_SOURCE_BLUETOOTH])
        XCTAssertEqual(vm.allInputSources, [0, 1, 4, 5, 6, 2, 3, 7])
        XCTAssertFalse(vm.inputSourceSelectable(INPUT_SOURCE_SPDIF))
        XCTAssertTrue(vm.inputSourceSelectable(INPUT_SOURCE_I2S))
    }

    func testLiveSourceShownWhenNoLongerSelectable() {
        board.masks = InputSourceMasks(valid: bits([0, 1, 2, 4, 5, 6, 7]), selectable: bits([0, 1]))
        fetch()
        vm.inputSource = INPUT_SOURCE_BLUETOOTH
        XCTAssertEqual(vm.inputSourceOptions, [INPUT_SOURCE_USB, INPUT_SOURCE_SPDIF, INPUT_SOURCE_BLUETOOTH])
    }

    func testAirPlayHiddenWhenNotValid() {
        vm.airplayInputSupported = true
        vm.airplayInputEnabled = true
        board.masks = InputSourceMasks(valid: bits([0, 1, 2, 4, 5, 6, 7]), selectable: bits([0, 7]))
        fetch()
        XCTAssertFalse(vm.allInputSources.contains(INPUT_SOURCE_AIRPLAY))
        XCTAssertFalse(vm.inputSourceOptions.contains(INPUT_SOURCE_AIRPLAY))
        XCTAssertFalse(vm.inputSourceSelectable(INPUT_SOURCE_AIRPLAY))
    }

    /// The device's valid mask is trusted as is: no ADAT on RP2040, no Bluetooth without a radio.
    func testValidMaskDecidesWhatExists() {
        vm.platformName = "RP2040"
        vm.bluetoothInputSupported = true
        vm.adatInputSupported = true
        board.masks = InputSourceMasks(valid: bits([0, 1, 2, 4, 5, 6]), selectable: bits([0, 1]))
        fetch()
        XCTAssertEqual(vm.allInputSources, [0, 1, 4, 5, 6, 2])
        XCTAssertFalse(vm.nameableInputSources.contains(INPUT_SOURCE_BLUETOOTH), "no Source Names row")
        XCTAssertEqual(PresetDocumentApply.wirelessSourceSkip(INPUT_SOURCE_BLUETOOTH, vm: vm),
                       "Input source Bluetooth (this device has no Bluetooth input)")
    }

    func testSelectableIsKeptWithinValid() {
        let m = InputSourceMasks(reply: Data([0x03, 0x00, 0x83, 0x01]))
        XCTAssertEqual(m?.selectable, 0x0003)
        XCTAssertFalse(m?.isSelectable(INPUT_SOURCE_BLUETOOTH) == true)
    }

    // MARK: Fallback

    /// What the picker offered before INPUT.SOURCES existed, written out per source.
    private func legacyOptions() -> (all: [Int], options: [Int]) {
        var all = [INPUT_SOURCE_USB]
        all += (0..<(vm.multiSpdifSupported ? vm.spdifInputCount : 1)).map(vm.spdifSource(forIndex:))
        if vm.i2sInputSupported { all.append(INPUT_SOURCE_I2S) }
        if vm.adatInputSupported { all.append(INPUT_SOURCE_ADAT) }
        if vm.bluetoothInputSupported { all.append(INPUT_SOURCE_BLUETOOTH) }
        if vm.airplayInputSupported { all.append(INPUT_SOURCE_AIRPLAY) }
        func selectable(_ s: Int) -> Bool {
            switch s {
            case INPUT_SOURCE_USB: return true
            case INPUT_SOURCE_I2S: return vm.i2sInputSupported && vm.i2sInputEnabled
            case INPUT_SOURCE_ADAT: return vm.adatInputSupported && vm.adatInputEnabled && vm.adatInputPin != ADAT_INPUT_PIN_UNSET
            case INPUT_SOURCE_BLUETOOTH: return vm.bluetoothInputSupported && vm.bluetoothInputEnabled
            case INPUT_SOURCE_AIRPLAY: return vm.airplayInputSupported && vm.airplayInputEnabled
            default:
                guard let i = vm.spdifIndex(forSource: s) else { return false }
                return vm.spdifRxEnabled && i < (vm.multiSpdifSupported ? min(vm.spdifRxCount, vm.spdifInputCount) : 1)
            }
        }
        return (all, all.filter { selectable($0) || $0 == vm.inputSource })
    }

    private func assertMatchesLegacy(_ label: String, line: UInt = #line) {
        XCTAssertNil(vm.deviceInputSourceMasks)
        let legacy = legacyOptions()
        XCTAssertEqual(vm.allInputSources, legacy.all, label, line: line)
        XCTAssertEqual(vm.inputSourceOptions, legacy.options, label, line: line)
    }

    func testFallbackMatchesTheOldRules() {
        fetch()
        assertMatchesLegacy("single S/PDIF, nothing else")

        vm.multiSpdifSupported = true
        vm.spdifInputCount = SPDIF_RX_NUM_INPUTS
        vm.spdifRxCount = 3
        vm.i2sInputSupported = true
        vm.i2sInputEnabled = true
        assertMatchesLegacy("RP2040 wired: three S/PDIF and I2S")

        vm.spdifRxEnabled = false
        vm.inputSource = INPUT_SOURCE_SPDIF2
        assertMatchesLegacy("S/PDIF block off while S/PDIF 2 is live")

        vm.inputSource = INPUT_SOURCE_USB
        vm.spdifRxEnabled = true
        vm.adatInputSupported = true
        vm.adatInputEnabled = true
        vm.adatInputPin = ADAT_INPUT_PIN_UNSET
        vm.bluetoothInputSupported = true
        vm.bluetoothInputEnabled = true
        vm.airplayInputSupported = true
        vm.airplayInputEnabled = false
        assertMatchesLegacy("RP2350 radio: ADAT without a pin, AirPlay off")

        vm.adatInputPin = 10
        vm.airplayInputEnabled = true
        vm.spdifInputCount = 3
        vm.spdifRxCount = 4
        assertMatchesLegacy("everything on, count past the limit")
    }

    // MARK: Notification

    private func packet(valid: UInt16, selectable: UInt16, event: UInt8 = NOTIFY_EVT_INPUT_SOURCES) -> Data {
        Data([0x02, event, 0, 9, UInt8(valid & 0xFF), UInt8(valid >> 8),
              UInt8(selectable & 0xFF), UInt8(selectable >> 8)])
    }

    func testDecodesTheEvent() {
        XCTAssertEqual(NOTIFY_EVT_INPUT_SOURCES, 0x16, "notify.h NOTIFY_EVT_INPUT_SOURCES")
        XCTAssertEqual(InputSourceMasks(notification: packet(valid: 0x00FF, selectable: 0x0183)),
                       InputSourceMasks(valid: 0x00FF, selectable: 0x0083))
        XCTAssertNil(InputSourceMasks(notification: packet(valid: 0x00FF, selectable: 0x0003, event: 0x11)))
        XCTAssertNil(InputSourceMasks(notification: Data([0x02, 0x16, 0, 9, 0xFF, 0x00, 0x03])))
    }

    func testShortEventIsIgnored() {
        vm.applyInputSourcesEvent(packet(valid: 0x0003, selectable: 0x0003))
        vm.applyInputSourcesEvent(Data([0x02, 0x16, 0, 10, 0xFF, 0x01]))
        XCTAssertEqual(vm.deviceInputSourceMasks, InputSourceMasks(valid: 0x0003, selectable: 0x0003))
    }

    func testEventDrivesThePicker() {
        vm.applyInputSourcesEvent(packet(valid: bits([0, 1, 2, 4, 5, 6, 7]),
                                         selectable: bits([0, 2, 7])))
        XCTAssertEqual(vm.inputSourceOptions, [INPUT_SOURCE_USB, INPUT_SOURCE_I2S, INPUT_SOURCE_BLUETOOTH])
        vm.applyInputSourcesEvent(packet(valid: bits([0, 1, 2, 4, 5, 6, 7]), selectable: bits([0, 1])))
        XCTAssertEqual(vm.inputSourceOptions, [INPUT_SOURCE_USB, INPUT_SOURCE_SPDIF])
    }

    /// A GET answered before the event but delivered after it must not put the older masks back.
    func testEventBeatsAnInFlightRead() {
        board.masks = InputSourceMasks(valid: bits([0, 1]), selectable: bits([0]))
        board.gate = DispatchSemaphore(value: 0)
        let vm = self.vm!
        DispatchQueue.global().async { vm.fetchInputSources() }
        XCTAssertEqual(board.entered.wait(timeout: .now() + 2), .success)
        vm.applyInputSourcesEvent(packet(valid: bits([0, 1]), selectable: bits([0, 1])))
        board.gate?.signal()
        pump(0.2)
        XCTAssertEqual(vm.deviceInputSourceMasks, InputSourceMasks(valid: bits([0, 1]), selectable: bits([0, 1])))
        board.gate = nil
        fetch()
        XCTAssertEqual(vm.deviceInputSourceMasks, board.masks, "a read started after the event still lands")
    }
}
