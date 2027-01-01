import XCTest
import Combine
@testable import DSPi_Console

/// One display page and the panel power, stored on SET and read back on GET.
private final class PageFakeTransport: DeviceTransport {
    var session: LinkSessionID = 1
    var generation: UInt64 = 1
    var isConnected: Bool = true
    var isConnectedPublisher: AnyPublisher<Bool, Never> { Just(true).eraseToAnyPublisher() }
    var availableDevices: [DSPiDevice] = []
    var availableDevicesPublisher: AnyPublisher<[DSPiDevice], Never> { Just([]).eraseToAnyPublisher() }
    var selectedDevice: DSPiDevice? = nil
    var selectedDevicePublisher: AnyPublisher<DSPiDevice?, Never> { Just(nil).eraseToAnyPublisher() }
    var errorMessage: String? = nil
    var errorMessagePublisher: AnyPublisher<String?, Never> { Just(nil).eraseToAnyPublisher() }
    var deviceProtocol: DeviceProtocolState { .unknown }
    var deviceProtocolPublisher: AnyPublisher<DeviceProtocolState, Never> { Just(.unknown).eraseToAnyPublisher() }
    func sendControlRequest(request: UInt8, value: UInt16, index: UInt16, data: Data) {
        lock.lock(); defer { lock.unlock() }
        switch VendorCommand((index & 0xFF00) | UInt16(request)) {
        case VC.CS.DISPLAY_PAGE: page = data
        case VC.CS.DISPLAY_POWER: power = data
        default: return
        }
        writes += 1
        lastSlot = CS_LAST_SLOT_DISPLAY_FLAG | UInt8(value)
    }
    func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                           completion: @escaping (LinkStatus) -> Void) {
        sendControlRequest(request: request, value: value, index: index, data: data)
        completion(.ok)
    }
    func selectDevice(_ device: DSPiDevice) {}
    func reconnect() {}
    func disconnect() {}
    func markDisconnected() {}
    func addNotificationObserver(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable { AnyCancellable {} }

    private let lock = NSLock()
    private var page = Data(count: Int(CS_DISPLAY_PAGE_LEN))
    private(set) var power = Data(count: Int(CS_DISPLAY_POWER_LEN))
    private var lastSlot: UInt8 = 0
    private(set) var writes = 0

    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> {
        lock.lock(); defer { lock.unlock() }
        switch VendorCommand((index & 0xFF00) | UInt16(request)) {
        case VC.CS.DISPLAY_PAGE: return .success(page)
        case VC.CS.DISPLAY_POWER: return .success(power)
        case VC.CS.STATUS: return .success(Data([PIN_CONFIG_SUCCESS, lastSlot, 16]) + Data(count: Int(CS_STATUS_LEN) - 3))
        default: return .failure(.vcBusy)
        }
    }
}

/// Display pages apply on every tick of the channel list, so a slow read-back
/// of one tick must not undo the next.  No device.
@MainActor
final class DisplayPageQueueTests: XCTestCase {

    func testReadBackNeverUndoesANewerEdit() {
        let transport = PageFakeTransport()
        let vm = DSPViewModel(transport: transport)
        var expected: UInt16 = 0
        var regressions: [UInt16] = []
        // The first edit of `csDisplayPages` starts the comparison.
        let watch = vm.$csDisplayPages.dropFirst().sink { if $0[0].targets != expected { regressions.append($0[0].targets) } }
        for bit in 0..<6 {
            expected |= 1 << UInt16(bit)
            let page = CsDisplayPage(noun: UInt8(CS_NOUN_OUTPUT_GAIN), targets: expected, flags: CS_DPAGE_ACTIVE)
            vm.csDisplayPages[0] = page
            vm.queueDisplayPage(0, page)
            RunLoop.current.run(until: Date().addingTimeInterval(0.015))
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        XCTAssertEqual(regressions, [])
        XCTAssertEqual(vm.csDisplayPages[0].targets, 0b11_1111)
        XCTAssertEqual(vm.displayPageEdits[0], 0, "every edit is accounted for")
        XCTAssertGreaterThan(transport.writes, 1)
        // Settled, a read publishes again.
        expected = 0b11_1111
        vm.csDisplayPages[0].label = "stale"
        vm.fetchCsDisplayPage(0)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(vm.csDisplayPages[0].label, "")
        watch.cancel()
    }

    /// A burst of panel power edits ends with the last one on the device and on screen.
    func testPanelPowerKeepsTheNewestEdit() {
        let transport = PageFakeTransport()
        let vm = DSPViewModel(transport: transport)
        var edit = CsDisplayPower()
        let steps: [(inout CsDisplayPower) -> Void] = [
            { $0.dimAfter = 3 }, { $0.flags |= CS_DPWR_DIM_PLAYING }, { $0.offAfter = 10 }, { $0.flags |= CS_DPWR_HOST_SLEEP },
        ]
        for step in steps {
            step(&edit)
            vm.csDisplayPower = edit
            vm.queueDisplayPower(edit)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        XCTAssertEqual(transport.power, Data([3, 10, 3, 0]))
        XCTAssertEqual(vm.csDisplayPower, edit)
        XCTAssertEqual(vm.csDisplayLastStatus, PIN_CONFIG_SUCCESS)
    }
}
