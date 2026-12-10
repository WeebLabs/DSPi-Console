//
//  WiFiWireTests.swift
//  DSPi ConsoleTests
//
//  The UDP control framing, the DISCOVER and DNS-SD parsers, and which
//  commands are refused over Wi-Fi.  Pure values, no sockets.
//

import XCTest
@testable import DSPi_Console

final class WiFiWireTests: XCTestCase {

    static let serial = "0123456789ABCDEF"
    static let mac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x00, 0x01]

    /// A DISCOVER reply payload of `length` bytes, 48 at the least.  Bytes past
    /// 48 carry `serial` first, then 0xEE filler.
    static func discoverPayload(length: Int = 48, wire: UInt8 = 1, serial: [UInt8]? = nil,
                                name: String = "DSPi-Test", port: UInt16 = WiFiTuning.defaultPort) -> Data {
        var p = [UInt8](repeating: 0, count: length)
        p[0] = wire; p[1] = 1
        p[2] = 1; p[3] = 1; p[4] = 7; p[5] = 3
        p[6] = 1; p[7] = 0x03
        p.replaceSubrange(8..<14, with: mac)
        p[14] = UInt8(port & 0xFF); p[15] = UInt8(port >> 8)
        let n = Array(name.utf8)
        p.replaceSubrange(16..<(16 + n.count), with: n)
        if length > 48 {
            for i in 48..<length { p[i] = 0xEE }
            if let s = serial { p.replaceSubrange(48..<(48 + min(s.count, length - 48)), with: s.prefix(length - 48)) }
        }
        return Data(p)
    }

    static func discoverReply(_ payload: Data, status: UInt8 = 0) -> Data {
        WiFiWire.Reply(type: .discover, seq: 0x5150, status: status, payload: payload).encode()
    }

    // MARK: - Requests

    func testDiscoverRequestExactBytes() {
        let d = WiFiWire.Request(type: .discover, seq: 0x5150, token: Data()).encode()
        XCTAssertEqual([UInt8](d), [0xA5, 0x10, 0x50, 0x51] + [UInt8](repeating: 0, count: 16))
        XCTAssertEqual(d.count, WiFiWire.requestHeaderSize)
    }

    func testRequestRoundTrip() {
        let r = WiFiWire.Request(type: .set, seq: 0x1234, token: Data([1, 2, 3, 4, 5, 6, 7, 8]),
                                 bRequest: 0x50, wValue: 3, wIndex: 0x0500, wLength: 2,
                                 payload: Data([0xAA, 0xBB]))
        let d = r.encode()
        XCTAssertEqual(d.count, 22)
        XCTAssertEqual(WiFiWire.Request.decode(d), r)
    }

    func testShortTokenIsZeroPadded() {
        let d = WiFiWire.Request(type: .get, seq: 1, token: Data([9, 9])).encode()
        XCTAssertEqual([UInt8](d[4..<12]), [9, 9, 0, 0, 0, 0, 0, 0])
    }

    func testRequestDecodeRejectsGarbage() {
        XCTAssertNil(WiFiWire.Request.decode(Data([0xA5, 0x10])))
        XCTAssertNil(WiFiWire.Request.decode(Data([0x00, 0x10] + [UInt8](repeating: 0, count: 18))))
        XCTAssertNil(WiFiWire.Request.decode(Data([0xA5, 0x77] + [UInt8](repeating: 0, count: 18))))
    }

    // MARK: - Replies and notifications

    func testReplyRoundTrip() {
        let r = WiFiWire.Reply(type: .get, seq: 7, status: 0x16, payload: Data([1, 2, 3]))
        XCTAssertEqual(WiFiWire.decode(r.encode()), .reply(r))
    }

    func testTruncatedReplyRejected() {
        let d = WiFiWire.Reply(type: .get, seq: 7, status: 0, payload: Data([1, 2, 3])).encode()
        XCTAssertNil(WiFiWire.decode(d.dropLast()))
        XCTAssertNil(WiFiWire.decode(d.prefix(5)))
    }

    func testGarbageRejected() {
        XCTAssertNil(WiFiWire.decode(Data()))
        XCTAssertNil(WiFiWire.decode(Data([0x00, 0x82, 0, 0, 0, 0, 0, 0])))
        // A request type without the reply bit is not a reply.
        XCTAssertNil(WiFiWire.decode(Data([0xA5, 0x02, 0, 0, 0, 0, 0, 0])))
        XCTAssertNil(WiFiWire.decode(Data([0xA5, 0xFF, 0, 0, 0, 0, 0, 0])))
    }

    func testNotificationDecode() {
        let d = Data([0xA5, 0x40, 0x01, 0x00, 0x03, 0x00, 0xAA, 0xBB, 0xCC])
        XCTAssertEqual(WiFiWire.decode(d), .notification(Data([0xAA, 0xBB, 0xCC])))
        XCTAssertNil(WiFiWire.decode(d.dropLast()))
        XCTAssertNil(WiFiWire.decode(Data([0xA5, 0x40, 0x01])))
    }

    // MARK: - DISCOVER replies

    func testDiscover48ByteReplyHasNoSerial() throws {
        let a = try XCTUnwrap(WiFiWire.parseDiscoverReply(Self.discoverReply(Self.discoverPayload()), host: "192.0.2.10"))
        XCTAssertEqual(a.source, .discover)
        XCTAssertNil(a.serial)
        XCTAssertEqual(a.mac, "02:00:00:00:00:01")
        XCTAssertEqual(a.name, "DSPi-Test")
        XCTAssertEqual(a.port, WiFiTuning.defaultPort)
        XCTAssertEqual(a.host, "192.0.2.10")
        XCTAssertEqual(a.platform, 1)
        XCTAssertEqual(a.firmware, FirmwareVersion(1, 1, 7, 3))
        XCTAssertEqual(a.vendorMajor, 1)
        XCTAssertEqual(a.wireVersion, 1)
        XCTAssertEqual(a.tokenProvisioned, true)
    }

    func testDiscover64ByteReplyCarriesSerial() throws {
        let p = Self.discoverPayload(length: 64, serial: Array(Self.serial.utf8), port: 50000)
        let a = try XCTUnwrap(WiFiWire.parseDiscoverReply(Self.discoverReply(p), host: "192.0.2.10"))
        XCTAssertEqual(a.serial, Self.serial)
        XCTAssertEqual(a.port, 50000)
    }

    func testLongerReplyIgnoresExtraBytes() throws {
        let p = Self.discoverPayload(length: 80, serial: Array(Self.serial.utf8))
        let a = try XCTUnwrap(WiFiWire.parseDiscoverReply(Self.discoverReply(p), host: "192.0.2.10"))
        XCTAssertEqual(a.serial, Self.serial)
        XCTAssertEqual(a.name, "DSPi-Test")
    }

    func testBadSerialFieldIgnored() throws {
        let lower = Self.discoverPayload(length: 64, serial: Array("0123456789abcdef".utf8))
        XCTAssertNil(try XCTUnwrap(WiFiWire.parseDiscoverReply(Self.discoverReply(lower), host: "192.0.2.10")).serial)
        let nonHex = Self.discoverPayload(length: 64, serial: Array("0123456789ABCDEZ".utf8))
        XCTAssertNil(try XCTUnwrap(WiFiWire.parseDiscoverReply(Self.discoverReply(nonHex), host: "192.0.2.10")).serial)
        // Ten serial bytes then nothing: too short to be a serial at all.
        let short = Self.discoverPayload(length: 58, serial: Array("0123456789".utf8))
        let a = try XCTUnwrap(WiFiWire.parseDiscoverReply(Self.discoverReply(short), host: "192.0.2.10"))
        XCTAssertNil(a.serial)
        XCTAssertEqual(a.mac, "02:00:00:00:00:01")
    }

    func testDiscoverRejects() {
        XCTAssertNil(WiFiWire.parseDiscoverReply(Self.discoverReply(Self.discoverPayload(wire: 2)), host: "192.0.2.10"))
        XCTAssertNil(WiFiWire.parseDiscoverReply(Self.discoverReply(Self.discoverPayload(), status: 0x09), host: "192.0.2.10"))
        XCTAssertNil(WiFiWire.parseDiscoverReply(Self.discoverReply(Self.discoverPayload().prefix(47)), host: "192.0.2.10"))
        let notDiscover = WiFiWire.Reply(type: .get, seq: 1, status: 0, payload: Self.discoverPayload()).encode()
        XCTAssertNil(WiFiWire.parseDiscoverReply(notDiscover, host: "192.0.2.10"))
    }

    // MARK: - Bonjour

    func testBonjourWithSerial() throws {
        let a = try XCTUnwrap(WiFiWire.parseBonjour(
            instance: "DSPi-0001", host: "192.0.2.10", port: WiFiTuning.defaultPort,
            txt: ["txtvers": "1", "wire": "1", "vc": "1", "plat": "rp2350", "fw": "1.1.7-beta3", "sn": Self.serial]))
        XCTAssertEqual(a.source, .bonjour)
        XCTAssertEqual(a.serial, Self.serial)
        XCTAssertEqual(a.platform, 1)
        XCTAssertEqual(a.firmware, FirmwareVersion(1, 1, 7, 3))
        XCTAssertEqual(a.vendorMajor, 1)
        XCTAssertEqual(a.instance, "DSPi-0001")
        XCTAssertNil(a.mac)
    }

    func testBonjourWithoutSerial() throws {
        let a = try XCTUnwrap(WiFiWire.parseBonjour(
            instance: "DSPi-0001", host: "192.0.2.10", port: WiFiTuning.defaultPort,
            txt: ["txtvers": "1", "wire": "1", "vc": "1", "plat": "rp2040", "fw": "1.1.7"]))
        XCTAssertNil(a.serial)
        XCTAssertEqual(a.platform, 0)
        XCTAssertEqual(a.firmware, FirmwareVersion(1, 1, 7))
    }

    func testBonjourOtherWireVersionRejected() {
        XCTAssertNil(WiFiWire.parseBonjour(instance: "x", host: "192.0.2.10", port: 1, txt: ["wire": "2"]))
    }

    // MARK: - Status and refusals

    func testLinkStatus() {
        XCTAssertEqual(WiFiWire.linkStatus(0x08), .noDevice)
        XCTAssertEqual(WiFiWire.linkStatus(0x09), .noDevice)
        XCTAssertEqual(WiFiWire.linkStatus(0x16), .vcBlocked)
        XCTAssertEqual(WiFiWire.linkStatus(0x00), .ok)
    }

    func testRefusedOverWiFi() {
        XCTAssertTrue(WiFiWire.isRefusedOverWiFi(VC.SYS.ENTER_BOOTLOADER, isSet: true))
        // Allowed over Wi-Fi since firmware 908d029.
        for cmd in [VC.STORE.FACTORY_RESET, VC.INPUT.SPDIF_RX_PIN, VC.CLOCK.MCK_PIN, VC.CS.BINDING,
                    VC.RADIO.WIFI_ENABLE, VC.RADIO.WIFI_COUNTRY] {
            XCTAssertFalse(WiFiWire.isRefusedOverWiFi(cmd, isSet: true), "\(cmd)")
        }
        XCTAssertTrue(WiFiWire.isRefusedOverWiFi(VC.XPORT.UART_CONFIG, isSet: true))
        // Allowed over Wi-Fi since firmware 0ae2558.
        for pin in [VC.OUTPUT.PIN, VC.OUTPUT.PIN_R, VC.OUTPUT.ADAT_TX_PIN, VC.OUTPUT.DAC_MUTE_CONFIG] {
            XCTAssertFalse(WiFiWire.isRefusedOverWiFi(pin, isSet: true), "\(pin)")
        }
        XCTAssertTrue(WiFiWire.isRefusedOverWiFi(VC.MEAS.RTA_BANDS_ALL, isSet: false))
        XCTAssertFalse(WiFiWire.isRefusedOverWiFi(VC.STORE.ALL_PARAMS, isSet: true))
        XCTAssertFalse(WiFiWire.isRefusedOverWiFi(VC.STORE.ALL_PARAMS, isSet: false))
        XCTAssertTrue(WiFiWire.isRefusedOverWiFi(VC.RADIO.CTRL_TOKEN, isSet: true))
        XCTAssertFalse(WiFiWire.isRefusedOverWiFi(VC.ROUTE.MASTER_VOLUME, isSet: true))
    }
}
