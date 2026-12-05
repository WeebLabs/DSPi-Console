import XCTest
import Combine
@testable import DSPi_Console

/// PWM output slot type (wire V38): the pins section layout, the pair rule, and
/// how a bulk image and PARAM_CHANGED notifications land in the view model.
/// No device: a fake transport serves the bulk image.
final class PwmWireTests: XCTestCase {

    /// Serves `bulk` for the ALL_PARAMS read and refuses everything else.
    private final class BulkTransport: DeviceTransport {
        let bulk: Data
        init(bulk: Data) { self.bulk = bulk }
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
        func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> {
            length == BULK_PARAMS_SIZE ? .success(bulk) : .failure(.noDevice)
        }
        func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                               completion: @escaping (LinkStatus) -> Void) { completion(.noDevice) }
        func addNotificationObserver(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable {
            AnyCancellable {}
        }
    }

    private func pump() { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }

    /// An RP2350 image with slot 1 on PWM pins 10/11 at Low and a level byte out of range.
    private func bulkImage() -> Data {
        var d = Data(count: Int(BULK_PARAMS_SIZE))
        d[0] = UInt8(WIRE_FORMAT_VERSION)
        d[1] = 1                                  // RP2350
        d[2] = 16
        d[3] = 8
        d[4] = 8
        d[BULK_I2S_OFFSET] = OUTPUT_TYPE_PWM
        d[BULK_PINS_OFFSET] = 4
        for (i, p) in [10, 7, 8, 9].enumerated() { d[BULK_PINS_OFFSET + 1 + i] = UInt8(p) }
        for (i, p) in [11, 6, 9, 8].enumerated() { d[BULK_PINS_R_OFFSET + i] = UInt8(p) }
        for (i, l) in [PWM_LEVEL_LOW, PWM_LEVEL_MEDIUM, PWM_LEVEL_HIGH, 7].enumerated() { d[BULK_PWM_LEVELS_OFFSET + i] = l }
        return d
    }

    // MARK: - Layout

    /// WirePinConfig is num, pins[4], pins_r[4], pwm_levels[4], reserved[3]: 16 bytes.
    func testPinsSectionLayout() {
        XCTAssertEqual(WIRE_FORMAT_VERSION, 38)
        XCTAssertEqual(Int(BULK_PARAMS_SIZE), 5920)
        XCTAssertEqual(BULK_PINS_OFFSET, 736)
        XCTAssertEqual(BULK_PINS_R_OFFSET, 741)
        XCTAssertEqual(BULK_PWM_LEVELS_OFFSET, 745)
        XCTAssertEqual(BULK_PWM_LEVELS_OFFSET + WIRE_MAX_PIN_OUTPUTS + 3, BULK_EQ_OFFSET)
        XCTAssertEqual(WIRE_MAX_PIN_OUTPUTS, 4)
        XCTAssertEqual(WIRE_MAX_OUTPUT_CHANNELS, 8)
    }

    func testTypeAndLevelValues() {
        XCTAssertEqual(OUTPUT_TYPE_SPDIF, 0)
        XCTAssertEqual(OUTPUT_TYPE_I2S, 1)
        XCTAssertEqual(OUTPUT_TYPE_PWM, 2)
        XCTAssertEqual([PWM_LEVEL_LOW, PWM_LEVEL_MEDIUM, PWM_LEVEL_HIGH], [0, 1, 2])
        XCTAssertEqual(PWM_LEVEL_DEFAULT, PWM_LEVEL_HIGH)
        XCTAssertEqual(OUTPUT_PIN_DEFAULTS, [6, 7, 8, 9])
        XCTAssertEqual(OUTPUT_PIN_R_DEFAULTS, [7, 6, 9, 8])
        for (l, r) in zip(OUTPUT_PIN_DEFAULTS, OUTPUT_PIN_R_DEFAULTS) {
            XCTAssertTrue(pwmPinsPair(l, r), "default pins \(l)/\(r) must pair")
        }
    }

    // MARK: - Pair rule (firmware audio_pwm_pin_pair_slice)

    func testPwmPinsPair() {
        XCTAssertTrue(pwmPinsPair(10, 11))
        XCTAssertTrue(pwmPinsPair(11, 10), "either channel may be the left one")
        XCTAssertFalse(pwmPinsPair(10, 10))
        XCTAssertFalse(pwmPinsPair(10, 12), "different slices")
        XCTAssertFalse(pwmPinsPair(10, 26), "same slice, same channel")
        XCTAssertTrue(pwmPinsPair(10, 27), "GPIO 16+ wrap onto slices 0-7")
        XCTAssertEqual(pwmSlice(of: 33), 8, "RP2350B pins 32+ use slices 8-11")
        XCTAssertTrue(pwmPinsPair(32, 33))
        XCTAssertFalse(pwmPinsPair(0, 32))
    }

    // MARK: - Bulk and notifications

    func testBulkImageLandsPinsTypesAndLevels() {
        let vm = DSPViewModel(transport: BulkTransport(bulk: bulkImage()))
        XCTAssertTrue(vm.fetchAllParams(markDisconnectedOnFailure: false))
        pump()
        XCTAssertEqual(vm.outputSlotTypes.prefix(4), [OUTPUT_TYPE_PWM, 0, 0, 0])
        XCTAssertEqual(vm.outputPins, [10, 7, 8, 9])
        XCTAssertEqual(vm.outputPinsR, [11, 6, 9, 8])
        XCTAssertEqual(vm.pwmLevels, [PWM_LEVEL_LOW, PWM_LEVEL_MEDIUM, PWM_LEVEL_HIGH, PWM_LEVEL_HIGH],
                       "an out-of-range level clamps to High")
        XCTAssertTrue(vm.anySlotIsPWM)
        XCTAssertEqual(vm.numOutputChannels, 8)
    }

    func testWrongWireVersionIsRefused() {
        var bulk = bulkImage()
        bulk[0] = 37
        let vm = DSPViewModel(transport: BulkTransport(bulk: bulk))
        XCTAssertFalse(vm.fetchAllParams(markDisconnectedOnFailure: false))
        pump()
        XCTAssertEqual(vm.firmwareWireFormatVersion, 37)
        XCTAssertFalse(vm.firmwareSupportsPWM)
    }

    /// A left-pin SET that drags the right pin notifies both bytes; each lands on its own array.
    func testPinNotificationsLandOnTheirArrays() {
        let vm = DSPViewModel(transport: BulkTransport(bulk: bulkImage()))
        XCTAssertTrue(vm.fetchAllParams(markDisconnectedOnFailure: false))
        pump()
        vm.applyNotifiedParamChange(offset: UInt16(BULK_PINS_OFFSET + 1 + 2), size: 1, payload: Data([12]))
        vm.applyNotifiedParamChange(offset: UInt16(BULK_PINS_R_OFFSET + 2), size: 1, payload: Data([13]))
        vm.applyNotifiedParamChange(offset: UInt16(BULK_PWM_LEVELS_OFFSET + 3), size: 1, payload: Data([PWM_LEVEL_MEDIUM]))
        vm.applyNotifiedParamChange(offset: UInt16(BULK_I2S_OFFSET + 2), size: 1, payload: Data([OUTPUT_TYPE_PWM]))
        pump()
        XCTAssertEqual(vm.outputPins, [10, 7, 12, 9])
        XCTAssertEqual(vm.outputPinsR, [11, 6, 13, 8])
        XCTAssertEqual(vm.pwmLevels[3], PWM_LEVEL_MEDIUM)
        XCTAssertEqual(vm.outputSlotTypes.prefix(4), [OUTPUT_TYPE_PWM, 0, OUTPUT_TYPE_PWM, 0])
    }

    /// The latency options below 3 ms carry NOT_PWM; the app reads it off the flags byte.
    func testLatencyNotPwmFlag() {
        let barred = OutputLatencyOption(id: 3, flags: OUTPUT_LATENCY_FLAG_NOT_PWM, latencyUs: 2000, batchUs: 1000, effectiveUs: 2000)
        let free = OutputLatencyOption(id: 4, flags: 0, latencyUs: 3000, batchUs: 1000, effectiveUs: 3000)
        XCTAssertTrue(barred.notPWM)
        XCTAssertFalse(free.notPWM)
        XCTAssertEqual(OUTPUT_LATENCY_FLAG_NOT_PWM, 0x02)
    }
}
