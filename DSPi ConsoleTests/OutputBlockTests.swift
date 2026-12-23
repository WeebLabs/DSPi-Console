import XCTest
import Combine
@testable import DSPi_Console

/// The main output switch and count: the wire byte, how changes and refusals
/// land, what would stop a start, and what files carry.
@MainActor
final class OutputBlockTests: XCTestCase {

    /// An RP2350 that queues a switch or count change and makes it after `lag` reads.
    private final class BlockTransport: DeviceTransport {
        var bulk = Data(count: Int(BULK_PARAMS_SIZE))
        var live = OutputBlock(on: true, count: 4)
        var queued: OutputBlock?
        var lag = 3
        var refusal: LinkStatus?
        var claims: [PinClaim] = []
        private let lock = NSLock()

        var session: LinkSessionID = 1
        var generation: UInt64 = 1
        var isConnected: Bool { false }
        var isConnectedPublisher: AnyPublisher<Bool, Never> { Just(false).eraseToAnyPublisher() }
        var availableDevices: [DSPiDevice] = []
        var availableDevicesPublisher: AnyPublisher<[DSPiDevice], Never> { Just([]).eraseToAnyPublisher() }
        var selectedDevice: DSPiDevice?
        var selectedDevicePublisher: AnyPublisher<DSPiDevice?, Never> { Just(nil).eraseToAnyPublisher() }
        var errorMessage: String?
        var errorMessagePublisher: AnyPublisher<String?, Never> { Just(nil).eraseToAnyPublisher() }
        var deviceProtocol: DeviceProtocolState { .paged(major: 1, minor: 0) }
        var deviceProtocolPublisher: AnyPublisher<DeviceProtocolState, Never> { Just(deviceProtocol).eraseToAnyPublisher() }
        func selectDevice(_ device: DSPiDevice) {}
        func reconnect() {}
        func disconnect() {}
        func markDisconnected() {}
        func sendControlRequest(request: UInt8, value: UInt16, index: UInt16, data: Data) {}
        func addNotificationObserver(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable { AnyCancellable {} }

        func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> {
            lock.lock(); defer { lock.unlock() }
            switch VendorCommand(index & 0xFF00 | UInt16(request)) {
            case VC.STORE.ALL_PARAMS: return .success(bulk)
            case VC.OUTPUT.SLOT_COUNT:
                if let next = queued { lag -= 1; if lag <= 0 { live = next; queued = nil } }
                return .success(Data([UInt8(live.count)]))
            case VC.OUTPUT.ENABLE: return .success(Data([live.on ? 1 : 0]))
            case VC.SYS.PIN_CLAIMS:
                var d = Data([1, 0, 0, 0, UInt8(claims.count), 0, 0, 0])
                for c in claims { d += [c.gpio, c.functionID, c.index, (c.active ? 0 : 1) | c.role << 2 | c.csType << 4] }
                return .success(d)
            default: return .failure(.noDevice)
            }
        }

        func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                               completion: @escaping (LinkStatus) -> Void) {
            lock.lock(); defer { lock.unlock() }
            if let refusal { return completion(refusal) }
            var next = queued ?? live
            switch VendorCommand(index & 0xFF00 | UInt16(request)) {
            case VC.OUTPUT.SLOT_COUNT: next.count = Int(data[data.startIndex])
            case VC.OUTPUT.ENABLE: next.on = data[data.startIndex] != 0
            default: return completion(.vcUnknown)
            }
            queued = next
            completion(.ok)
        }
    }

    private func claim(_ gpio: UInt8, _ fn: PinFunction, _ idx: UInt8 = 0, csType: Int = 0) -> PinClaim {
        PinClaim(gpio: gpio, functionID: fn.rawValue, index: idx, active: true, role: 0, csType: UInt8(csType))
    }

    private func makeVM(_ transport: BlockTransport = BlockTransport(), platform: String = "RP2350",
                        on: Bool = true, count: Int = 4, claims: [PinClaim] = []) -> DSPViewModel {
        let vm = DSPViewModel(transport: transport)
        vm.platformName = platform
        vm.outputBlock = OutputBlock(on: on, count: count)
        vm.outputPins = [6, 7, 8, 9]
        vm.outputPinsR = [7, 6, 9, 8]
        var snap = PinMapSnapshot()
        snap.support = .supported
        snap.claims = claims
        vm.pinMap.injectForTesting(snap)
        return vm
    }

    private func pump(until done: @autoclosure () -> Bool = false, _ seconds: TimeInterval = 0.2) {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// Run a blocking call off main, as the page does.
    private func offMain<T>(_ work: @escaping () -> T) -> T {
        var result: T?
        let done = expectation(description: "off main")
        DispatchQueue.global().async { let r = work(); DispatchQueue.main.async { result = r; done.fulfill() } }
        wait(for: [done], timeout: 5)
        return result!
    }

    // MARK: The byte

    func testByteDecodesAndEncodes() {
        for on in [true, false] {
            for count in 1...4 {
                let b = OutputBlock(on: on, count: count)
                XCTAssertEqual(b.raw, UInt8(count) | (on ? 0 : 0x80))
                XCTAssertEqual(OutputBlock(raw: b.raw, slots: 4, hasSwitch: true), b)
            }
        }
    }

    /// Zero (a record from before the setting) and a count past the board mean every slot.
    func testByteFallbacks() {
        XCTAssertEqual(OutputBlock(raw: 0, slots: 4, hasSwitch: true), OutputBlock(on: true, count: 4))
        XCTAssertEqual(OutputBlock(raw: 7, slots: 4, hasSwitch: true).count, 4)
        XCTAssertEqual(OutputBlock(raw: 0x83, slots: 2, hasSwitch: false), OutputBlock(on: true, count: 2), "RP2040 has no switch")
    }

    func testBulkImage() {
        for (platform, channels, raw, want) in [(UInt8(1), UInt8(8), UInt8(0x82), OutputBlock(on: false, count: 2)),
                                                (0, 4, 0x81, OutputBlock(on: true, count: 1))] {
            let t = BlockTransport()
            t.bulk[0] = UInt8(WIRE_FORMAT_VERSION)
            t.bulk[1] = platform
            t.bulk[2] = channels == 8 ? 16 : 6
            t.bulk[3] = channels
            t.bulk[4] = channels == 8 ? 8 : 2
            t.bulk[BULK_OUTPUT_BLOCK_OFFSET] = raw
            let vm = DSPViewModel(transport: t)
            vm.pendingOutputBlock = want
            XCTAssertTrue(vm.fetchAllParams(markDisconnectedOnFailure: false))
            pump()
            XCTAssertEqual(vm.outputBlock, want)
            XCTAssertNil(vm.pendingOutputBlock)
        }
    }

    // MARK: Changes that land later

    func testAcceptedChangeIsPendingUntilTheDeviceMakesIt() {
        let t = BlockTransport()
        let vm = makeVM(t)
        XCTAssertEqual(offMain { vm.setOutputsEnabled(false) }, PIN_CONFIG_SUCCESS)
        XCTAssertEqual(vm.pendingOutputBlock, OutputBlock(on: false, count: 4))
        XCTAssertTrue(vm.outputBlock.on, "still running")
        XCTAssertTrue(vm.outputSlotInUse(0))
        XCTAssertTrue(offMain { vm.awaitOutputBlock(on: false) })
        pump()
        XCTAssertNil(vm.pendingOutputBlock)
        XCTAssertEqual(vm.outputBlock, OutputBlock(on: false, count: 4))
    }

    func testChangeThatNeverLandsShowsWhatRuns() {
        let t = BlockTransport()
        t.lag = .max
        let vm = makeVM(t)
        XCTAssertEqual(offMain { vm.setOutputSlotCount(2) }, PIN_CONFIG_SUCCESS)
        XCTAssertFalse(offMain { vm.awaitOutputBlock(count: 2, timeout: 0.1) })
        pump()
        XCTAssertNil(vm.pendingOutputBlock)
        XCTAssertEqual(vm.outputBlock.count, 4)
    }

    func testRefusalChangesNothing() {
        let t = BlockTransport()
        t.refusal = .vcPinInUse
        let vm = makeVM(t, on: false)
        XCTAssertEqual(offMain { vm.setOutputsEnabled(true) }, PIN_CONFIG_PIN_IN_USE)
        pump()
        XCTAssertNil(vm.pendingOutputBlock)
        XCTAssertFalse(vm.outputBlock.on)
    }

    /// Another host's change is notified when accepted, before it is live.
    func testNotificationIsFollowedToTheLiveState() {
        let t = BlockTransport()
        t.queued = OutputBlock(on: false, count: 3)
        let vm = makeVM(t)
        vm.applyNotifiedParamChange(offset: UInt16(BULK_OUTPUT_BLOCK_OFFSET), size: 1, payload: Data([0x83]))
        XCTAssertEqual(vm.pendingOutputBlock, OutputBlock(on: false, count: 3))
        XCTAssertTrue(vm.outputBlock.on)
        pump(until: vm.pendingOutputBlock == nil, 3)
        XCTAssertEqual(vm.outputBlock, OutputBlock(on: false, count: 3))
    }

    // MARK: Slots in use

    /// A PWM or I2S type on a slot that is not in use bars nothing.
    func testTypesCountOnlyOnSlotsInUse() {
        let vm = makeVM(count: 2)
        vm.outputSlotTypes = [0, 0, OUTPUT_TYPE_PWM, OUTPUT_TYPE_I2S]
        XCTAssertFalse(vm.anySlotIsPWM)
        XCTAssertFalse(vm.anySlotIsI2S)
        vm.pendingOutputBlock = OutputBlock(on: true, count: 3)
        XCTAssertTrue(vm.anySlotIsPWM, "about to start")
        vm.pendingOutputBlock = nil
        vm.outputBlock = OutputBlock(on: false, count: 4)
        XCTAssertFalse(vm.anySlotIsPWM)
        XCTAssertFalse(vm.outputSlotStopped(0), "slot 1 is the timing reference")
        XCTAssertTrue(vm.outputSlotStopped(1))
    }

    // MARK: What stops a start

    private func texts(_ vm: DSPViewModel, on: Bool = true, _ count: Int) -> [String] {
        vm.outputStartProblems(for: OutputBlock(on: on, count: count)).map(\.named)
    }

    func testStartProblemsNamePinAndHolder() {
        let vm = makeVM(count: 2, claims: [claim(6, .output, 0), claim(7, .output, 1), claim(8, .adatTx), claim(9, .uartCtrl)])
        XCTAssertEqual(texts(vm, 3), ["Output 3: GPIO 8 is held by ADAT Output"])
        XCTAssertEqual(texts(vm, 4).count, 2)
        XCTAssertEqual(texts(vm, 1), [], "lowering is never refused")
        XCTAssertEqual(texts(vm, on: false, 4), [], "nothing starts")
    }

    /// Two slots that start together are checked against each other.
    func testStartingSlotsAreCheckedAsOneUnit() {
        let vm = makeVM(on: false)
        vm.outputPins = [6, 6, 8, 9]
        XCTAssertEqual(texts(vm, 4), ["Output 2: GPIO 6 is also set on Output 1"])
        XCTAssertEqual(texts(vm, 1), [])
    }

    func testI2SClockPairIsCheckedWhenASlotBringsItUp() {
        let vm = makeVM(on: false, claims: [claim(15, .controlSurface, 2)])
        vm.outputSlotTypes = [OUTPUT_TYPE_I2S, 0, 0, 0]
        XCTAssertEqual(texts(vm, 1), ["I2S clock pin GPIO 15 is held by Control Surface 3"])
        vm.i2sInputEnabled = true
        XCTAssertEqual(texts(vm, 1), [], "the I2S input runs the pair already")
        vm.i2sInputEnabled = false
        vm.outputPins[1] = 14
        vm.pinMap.injectForTesting(PinMapSnapshot())
        XCTAssertEqual(texts(vm, 2), ["I2S clock pin GPIO 14 is also set on Output 2"])
    }

    func testPwmRules() {
        let vm = makeVM(on: false)
        vm.outputSlotTypes = [OUTPUT_TYPE_PWM, OUTPUT_TYPE_PWM, 0, 0]
        // Factory pins: 6/7 and 7/6 are the same pair.
        XCTAssertEqual(texts(vm, 1), [], "a count of 1 leaves GPIO 7 free")
        XCTAssertFalse(texts(vm, 2).isEmpty)
        vm.outputPins = [6, 8, 8, 9]
        vm.outputPinsR = [7, 9, 9, 8]
        XCTAssertEqual(texts(vm, 2), [], "GPIO 8 and 9 are free at a count of 2")
        vm.outputPins = [6, 22, 8, 9]
        vm.outputPinsR = [7, 23, 9, 8]
        XCTAssertEqual(texts(vm, 2), ["Output 2: GPIO 22/23 use the same PWM hardware as Output 1"])
        vm.pinMap.injectForTesting({ var s = PinMapSnapshot(); s.claims = [claim(22, .controlSurface, 0, csType: CS_TYPE_LED_PWM)]; return s }())
        XCTAssertEqual(texts(vm, 1), ["Output 1: GPIO 6/7 use the same PWM hardware as Control Surface 1 on GPIO 22"])
        vm.pinMap.injectForTesting(PinMapSnapshot())
        vm.outputLatencyOptions = [OutputLatencyOption(id: 3, flags: OUTPUT_LATENCY_FLAG_NOT_PWM, latencyUs: 2000, batchUs: 1000, effectiveUs: 2000)]
        vm.outputLatencyStatus.requestedId = 3
        XCTAssertEqual(texts(vm, 1), ["Output 1: PWM needs an output latency of 3 ms or more"])
    }

    // MARK: Messages

    /// The refusal is described from a fresh claim list, not the cached map.
    func testRefusalNamesPinAndHolder() {
        let t = BlockTransport()
        t.claims = [claim(6, .adatTx)]
        let vm = makeVM(t, on: false, count: 2)
        let target = OutputBlock(on: true, count: 2)
        let problems = offMain { vm.describeOutputRefusal(of: target) }
        XCTAssertEqual(DSPViewModel.outputRefusalMessage(PIN_CONFIG_PIN_IN_USE, target: target, enabling: true, problems: problems),
                       "Can't enable the main outputs. Output 1: GPIO 6 is held by ADAT Output")
        XCTAssertEqual(DSPViewModel.outputRefusalMessage(PIN_CONFIG_PIN_IN_USE, target: OutputBlock(on: true, count: 3), enabling: false, problems: []),
                       "Can't use 3 outputs: a pin it needs is in use")
        XCTAssertTrue(DSPViewModel.outputRefusalMessage(PIN_CONFIG_OUTPUT_ACTIVE, target: target, enabling: true, problems: []).contains("3 ms"))
        XCTAssertTrue(DSPViewModel.outputRefusalMessage(0xFF, target: target, enabling: true, problems: problems).contains("did not answer"))
    }

    func testNoticeWhenNothingPlays() {
        let vm = makeVM()
        vm.adatSupported = true
        vm.adatEnabled = false
        XCTAssertNil(vm.noMainOutputNotice(sampleRateHz: 96000), "the main outputs are on")
        vm.outputBlock.on = false
        XCTAssertEqual(vm.noMainOutputNotice(sampleRateHz: 48000)?.silent, true)
        vm.adatEnabled = true
        XCTAssertEqual(vm.noMainOutputNotice(sampleRateHz: 48000)?.silent, false)
        let high = vm.noMainOutputNotice(sampleRateHz: 88200)
        XCTAssertEqual(high?.silent, true)
        XCTAssertTrue(high?.text.contains("88.2 kHz") == true)
    }

    // MARK: Files

    func testFileCarriesBothSettings() throws {
        let vm = makeVM(on: false, count: 3)
        let io = PresetDocument.capture(from: vm).io
        XCTAssertEqual(io.outputsEnabled, false)
        XCTAssertEqual(io.outputSlotCount, 3)
        let back = try JSONDecoder().decode(PresetDocument.IoBlock.self, from: JSONEncoder().encode(io))
        XCTAssertEqual(back, io)
        let config = vm.currentPinIOConfig()
        XCTAssertEqual(config.outputsOn, false)
        XCTAssertEqual(config.outputCount, 3)
    }

    /// RP2040 has no switch to store.
    func testRP2040FileHasNoSwitch() {
        let vm = makeVM(platform: "RP2040", count: 1)
        let io = PresetDocument.capture(from: vm).io
        XCTAssertNil(io.outputsEnabled)
        XCTAssertEqual(io.outputSlotCount, 1)
        XCTAssertNil(vm.currentPinIOConfig().outputsOn)
    }

    func testOlderFileLeavesBothAlone() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(PresetDocument.IoBlock())) as? [String: Any])
        json["outputsEnabled"] = nil
        json["outputSlotCount"] = nil
        let io = try JSONDecoder().decode(PresetDocument.IoBlock.self, from: JSONSerialization.data(withJSONObject: json))
        let target = PresetDocumentApply.outputBlockTarget(io, current: makeVM(on: false, count: 2).currentPinIOConfig(), slots: 4)
        XCTAssertNil(target.on)
        XCTAssertNil(target.count)
        XCTAssertNil(target.skipped)
    }

    /// A file from a board with more outputs, or with a switch this board lacks.
    func testFileFromAnotherBoard() {
        var io = PresetDocument.IoBlock()
        io.outputSlotCount = 4
        io.outputsEnabled = false
        let target = PresetDocumentApply.outputBlockTarget(io, current: makeVM(platform: "RP2040", count: 1).currentPinIOConfig(), slots: 2)
        XCTAssertEqual(target.count, 2)
        XCTAssertNil(target.on)
        XCTAssertNotNil(target.skipped)
    }
}
