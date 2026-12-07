import XCTest
import Combine
@testable import DSPi_Console

/// Serves one published bin frame by byte offset, at most `replyCap` bytes a
/// reply, the way the firmware answers RTA_BINS off USB (VC_REPLY_MAX 256).
private final class BinChunkTransport: DeviceTransport {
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
    func sendControlRequest(request: UInt8, value: UInt16, index: UInt16, data: Data) {}
    func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                           completion: @escaping (LinkStatus) -> Void) { completion(.ok) }
    func selectDevice(_ device: DSPiDevice) {}
    func reconnect() {}
    func disconnect() {}
    func markDisconnected() {}
    func addNotificationObserver(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable {
        AnyCancellable {}
    }

    var frame = Data()
    var replyCap = 256
    /// Republishes the frame (new seq) after this many chunk reads; nil never.
    var republishAfter: Int? = nil
    /// The chunk read at this index (0 based) is lost in transit.
    var loseRead: Int? = nil
    private(set) var reads: [(offset: Int, length: Int)] = []

    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> {
        guard VendorCommand((index & 0xFF00) | UInt16(request)) == VC.MEAS.RTA_BINS else { return .failure(.vcUnknown) }
        reads.append((Int(value), Int(length)))
        if let k = loseRead, reads.count == k + 1 { return .failure(.timeout) }
        let off = Int(value)
        guard off < frame.count else { return .failure(.vcAddress) }
        let n = min(Int(length), replyCap, frame.count - off)
        let out = frame.subdata(in: off..<(off + n))
        if let k = republishAfter, reads.count == k { frame = Self.frame(seq: frame[2] &+ 1, nBins: 512) }
        return .success(out)
    }

    static func frame(seq: UInt8, nBins: Int) -> Data {
        var d = Data(count: RTA_BIN_HEADER_SIZE + nBins + 1)
        d[0] = RTA_CFG_VERSION
        d[1] = 0; d[2] = seq; d[3] = 10
        d[4] = 0x80; d[5] = 0xBB                 // 48000 Hz
        d[8] = UInt8(nBins & 0xFF); d[9] = UInt8(nBins >> 8)
        for i in 0..<nBins { d[RTA_BIN_HEADER_SIZE + i] = UInt8(truncatingIfNeeded: i) }
        d[RTA_BIN_HEADER_SIZE + nBins] = seq
        return d
    }
}

/// Over Wi-Fi (or a hub relaying it) a 1024-point bin frame (529 B) does not
/// fit one reply, so the analyser must assemble it from offset reads.
final class RtaWiFiChunkTests: XCTestCase {
    func testFullFrameAssemblesFromCappedReplies() {
        let t = BinChunkTransport()
        t.frame = BinChunkTransport.frame(seq: 7, nBins: 512)
        let f = RtaEngine.readBinFrame(transport: t, length: RTA_BIN_FRAME_MAX)
        XCTAssertEqual(f?.bins.count, 512)
        XCTAssertEqual(f?.seq, 7)
        XCTAssertEqual(f?.bins.last, 255)
        XCTAssertEqual(t.reads.map(\.offset), [0, 256, 512])
        XCTAssertTrue(t.reads.allSatisfy { $0.length <= RTA_BIN_FRAME_MAX })
    }

    /// A smaller transform stops as soon as the header's own length is in.
    func testSmallFrameStopsAtItsOwnLength() {
        let t = BinChunkTransport()
        t.frame = BinChunkTransport.frame(seq: 3, nBins: 128)
        XCTAssertEqual(RtaEngine.readBinFrame(transport: t, length: RTA_BIN_FRAME_MAX)?.bins.count, 128)
        XCTAssertEqual(t.reads.count, 1)
    }

    /// A republish between chunks is caught by the seq tail and read again.
    func testRepublishMidReadIsReread() {
        let t = BinChunkTransport()
        t.frame = BinChunkTransport.frame(seq: 7, nBins: 512)
        t.republishAfter = 1
        let f = RtaEngine.readBinFrame(transport: t, length: RTA_BIN_FRAME_MAX)
        XCTAssertEqual(f?.seq, 8)
        XCTAssertEqual(t.reads.count, 6)
    }

    /// A lost chunk abandons the frame at once: the display holds its last frame until the next tick.
    func testLostChunkAbandonsTheFrameWithoutASecondAttempt() {
        let t = BinChunkTransport()
        t.frame = BinChunkTransport.frame(seq: 7, nBins: 512)
        t.loseRead = 1
        XCTAssertNil(RtaEngine.readBinFrame(transport: t, length: RTA_BIN_FRAME_MAX))
        XCTAssertEqual(t.reads.count, 2)
    }
}
