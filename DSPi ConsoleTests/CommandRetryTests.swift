//
//  CommandRetryTests.swift
//  DSPi ConsoleTests
//
//  DSPi-Link spec 8.1 on the client: which statuses are resent, which are
//  final and shown, and that a resend never lands after a newer write.
//

import XCTest
import Combine
@testable import DSPi_Console

final class CommandRetryTests: XCTestCase {

    /// Answers each request from a script of statuses, then `.ok`.
    private final class ScriptedTransport: DeviceTransport {
        private let lock = NSLock()
        private var script: [LinkStatus]
        private(set) var sent: [(value: UInt16, data: Data)] = []
        private(set) var reads = 0
        var retriesTimedOutReads = false

        init(_ script: [LinkStatus]) { self.script = script }

        private func nextStatus() -> LinkStatus {
            lock.lock(); defer { lock.unlock() }
            return script.isEmpty ? .ok : script.removeFirst()
        }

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
        func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> {
            lock.lock(); reads += 1; lock.unlock()
            let status = nextStatus()
            return status == .ok ? .success(Data(count: Int(length))) : .failure(status)
        }
        func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                               completion: @escaping (LinkStatus) -> Void) {
            lock.lock(); sent.append((value, data)); lock.unlock()
            completion(nextStatus())
        }
        func addNotificationObserver(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable {
            AnyCancellable {}
        }
        var sentCount: Int { lock.lock(); defer { lock.unlock() }; return sent.count }
    }

    private let command = VC.ROUTE.MASTER_VOLUME

    private func set(_ t: ScriptedTransport, data: Data = Data([0, 0, 0xA0, 0xC1]),
                     retry: Bool = true) -> LinkStatus {
        t.setAndWait(command, data: data, retry: retry, timeout: 3)
    }

    // MARK: Retries

    func testRetryableStatusesAreResentUntilAccepted() {
        for status in [LinkStatus.busy, .bulkLocked, .vcBusy, .rateLimited, .crcError] {
            let t = ScriptedTransport([status, status])
            XCTAssertEqual(set(t), .ok, "\(status)")
            XCTAssertEqual(t.sentCount, 3, "\(status) resent twice")
        }
    }

    func testRetriesRunOutAndTheLastStatusIsFinal() {
        let t = ScriptedTransport(Array(repeating: .vcBusy, count: 10))
        XCTAssertEqual(set(t), .vcBusy)
        XCTAssertEqual(t.sentCount, CommandRetry.delays.count + 1)
    }

    func testFinalStatusesAreNotResent() {
        for status in [LinkStatus.vcValue, .denied, .timeout, .unsupported, .error, .tooLarge] {
            let t = ScriptedTransport([status])
            XCTAssertEqual(set(t), status)
            XCTAssertEqual(t.sentCount, 1, "\(status) is final")
        }
    }

    func testCallerThatResendsItselfGetsNoRetry() {
        let t = ScriptedTransport([.vcBusy])
        XCTAssertEqual(set(t, retry: false), .vcBusy)
        XCTAssertEqual(t.sentCount, 1)
    }

    /// A busy write is not resent once a newer write to the same control has
    /// gone out, or the old value could land after the new one.
    func testANewerWriteSupersedesTheResend() {
        let t = ScriptedTransport([.vcBusy])
        let first = expectation(description: "first")
        t.set(command, data: Data([0, 0, 0, 0])) { status in
            XCTAssertEqual(status, .ok, "superseded, so it reports nothing")
            first.fulfill()
        }
        // Lands before the first write's retry delay elapses.
        t.set(command, data: Data([0, 0, 0xA0, 0xC1])) { _ in }
        wait(for: [first], timeout: 2)
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(t.sent.map(\.data), [Data([0, 0, 0, 0]), Data([0, 0, 0xA0, 0xC1])],
                       "the old value was never resent")
    }

    func testReadsRetryBusyAndOnlyLinkRetriesATimeout() {
        let busy = ScriptedTransport([.vcBusy, .busy])
        XCTAssertNotNil(try? busy.get(VC.MEAS.LEVELS, length: 41).get())
        XCTAssertEqual(busy.reads, 3)

        let usb = ScriptedTransport([.timeout])
        XCTAssertEqual(usb.get(VC.MEAS.LEVELS, length: 41), .failure(.timeout))
        XCTAssertEqual(usb.reads, 1, "a USB timeout is not retried")

        let link = ScriptedTransport([.timeout])
        link.retriesTimedOutReads = true
        XCTAssertNotNil(try? link.get(VC.MEAS.LEVELS, length: 41).get())
        XCTAssertEqual(link.reads, 2, "a Link read gets one retry")
    }

    // MARK: Showing refusals

    func testEveryFinalRefusalIsReportedButNotALostLinkOrALock() {
        for status in [LinkStatus.denied, .unsupported, .tooLarge, .oversize, .blocked, .rateLimited,
                       .timeout, .vcBusy, .vcValue, .error] {
            XCTAssertTrue(VendorRefusal(command: command, value: 0, status: status).isReportable, "\(status)")
        }
        for status in [LinkStatus.ok, .noDevice, .locked] {
            XCTAssertFalse(VendorRefusal(command: command, value: 0, status: status).isReportable, "\(status)")
        }
    }
}
