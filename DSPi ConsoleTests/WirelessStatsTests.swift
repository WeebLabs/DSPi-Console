import XCTest
@testable import DSPi_Console

final class WirelessStatsTests: XCTestCase {
    private func put16(_ b: inout [UInt8], _ o: Int, _ v: UInt16) { b[o] = UInt8(v & 0xFF); b[o + 1] = UInt8(v >> 8) }
    private func put32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) { for i in 0..<4 { b[o + i] = UInt8((v >> (8 * i)) & 0xFF) } }

    func testBluetoothDecodesPlayoutAndSbc() throws {
        var b = [UInt8](repeating: 0, count: 256)
        b[0] = 0x08 | 0x20
        b[18] = 0x21; b[23] = 53
        put32(&b, 40, 7); put32(&b, 52, 41_500)
        b[167] = UInt8(bitPattern: -58)
        b[168] = 2
        put16(&b, 172, 9); put16(&b, 178, 120); put16(&b, 180, 1_125)
        put32(&b, 184, 3); put32(&b, 188, 45); put32(&b, 192, 2); put32(&b, 212, 1)
        put32(&b, 216, UInt32(bitPattern: -1_234)); put16(&b, 220, 87)
        let s = try XCTUnwrap(BluetoothStreamStats.fromData(audio: Data(b), aac: nil))
        XCTAssertTrue(s.connected && s.streaming)
        XCTAssertEqual(s.codecString, "SBC, bitpool 53")
        XCTAssertEqual(s.rssiDbm, -58)
        XCTAssertEqual(s.playoutString, "Playing")
        XCTAssertEqual(s.fillMs, 112.5, accuracy: 0.001)
        XCTAssertEqual(s.depthMs, 120)
        XCTAssertEqual(s.lowestFillFrames, 9)
        XCTAssertEqual(s.underruns, 3); XCTAssertEqual(s.underrunMs, 45)
        XCTAssertEqual(s.lateDropped, 2); XCTAssertEqual(s.sequenceGaps, 7); XCTAssertEqual(s.badFrames, 1)
        XCTAssertEqual(s.longestGapMs, 41.5, accuracy: 0.001)
        XCTAssertEqual(s.trimPpm, -12.34, accuracy: 0.001)
        XCTAssertEqual(s.cpuPercent, 8.7, accuracy: 0.001)
    }

    func testBluetoothAacAndNoSignalReading() throws {
        var b = [UInt8](repeating: 0, count: 256)
        b[0] = 0x28; b[167] = 0x80
        var a = [UInt8](repeating: 0, count: 48)
        a[1] = 1; put32(&a, 8, 255_600)
        let s = try XCTUnwrap(BluetoothStreamStats.fromData(audio: Data(b), aac: Data(a)))
        XCTAssertEqual(s.codecString, "AAC 256 kbit/s")
        XCTAssertNil(s.rssiDbm)
        XCTAssertNil(BluetoothStreamStats.fromData(audio: Data(b.prefix(100)), aac: nil))
    }

    func testBluetoothAptxIsNotShownAsSbc() throws {
        var b = [UInt8](repeating: 0, count: 256)
        b[0] = 0x28
        for (codec, name) in [(UInt8(2), "aptX HD"), (3, "aptX")] {
            var a = [UInt8](repeating: 0, count: 48)
            a[1] = codec
            let s = try XCTUnwrap(BluetoothStreamStats.fromData(audio: Data(b), aac: Data(a)))
            XCTAssertEqual(s.codecString, name)
        }
    }

    func testAirPlayDecodesSessionStreamAndWifi() throws {
        var st = [UInt8](repeating: 0, count: 156)
        st[1] = 4; st[4] = 192; st[5] = 168; st[6] = 1; st[7] = 20
        put32(&st, 24, 88_000); put32(&st, 40, 12_500)
        st[93] = 2; put32(&st, 96, UInt32(bitPattern: 250))
        var sr = [UInt8](repeating: 0, count: 240)
        put16(&sr, 2, 17); put16(&sr, 6, 150); put16(&sr, 14, 18)
        put32(&sr, 28, UInt32(bitPattern: -310))
        put32(&sr, 72 + 4 * 3, 4); put32(&sr, 72 + 4 * 4, 1)
        put32(&sr, 72 + 4 * 12, 30); put32(&sr, 72 + 4 * 13, 28)
        var w = [UInt8](repeating: 0, count: 40)
        w[0] = 3; w[4] = UInt8(bitPattern: -67); w[5] = 36; put16(&w, 16, 2)
        let s = try XCTUnwrap(AirPlayStreamStats.fromData(status: Data(st), stream: Data(sr), wifi: Data(w)))
        XCTAssertEqual(s.sessionString, "Streaming")
        XCTAssertEqual(s.peer, "192.168.1.20")
        XCTAssertEqual(s.playoutString, "Running")
        XCTAssertEqual(s.latencyMs, 150); XCTAssertEqual(s.ringPackets, 18)
        XCTAssertEqual(s.missedPackets, 4); XCTAssertEqual(s.underruns, 1)
        XCTAssertEqual(s.resendsAsked, 30); XCTAssertEqual(s.resendsReceived, 28)
        XCTAssertEqual(s.longestGapMs, 88, accuracy: 0.001)
        XCTAssertEqual(s.worstLatenessMs, 12.5, accuracy: 0.001)
        XCTAssertEqual(s.senderPpm, -3.1, accuracy: 0.001)
        XCTAssertEqual(s.missedMs, 4 * 352 / 44.1, accuracy: 0.001)
        XCTAssertEqual(wirelessSignalString(s.wifiRssi), "-67 dBm (Fair)")
        XCTAssertEqual(s.wifiChannel, 36); XCTAssertEqual(s.wifiLosses, 2)
    }

    func testAirPlayIdleHasNoPeerAndUnjoinedWifiNoSignal() throws {
        var st = [UInt8](repeating: 0, count: 156)
        st[4] = 10
        var w = [UInt8](repeating: 0, count: 40)
        w[0] = 2; w[4] = UInt8(bitPattern: -50)
        let s = try XCTUnwrap(AirPlayStreamStats.fromData(status: Data(st), stream: nil, wifi: Data(w)))
        XCTAssertEqual(s.peer, "-")
        XCTAssertNil(s.wifiRssi)
        XCTAssertEqual(s.resendsAsked, 0)
    }
}
