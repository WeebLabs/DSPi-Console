import XCTest
@testable import DSPi_Console

/// Wire-format tests for the Stereo Spatializer (stereo_spatializer_spec.md).
/// The pure-logic tests need no device; the live tests SKIP with none attached.
final class SpatializerWireTests: XCTestCase {

    func testCommandIds() {
        XCTAssertEqual(VC.FX.SPATIAL_CONFIG.id, 0x08B0)
        XCTAssertEqual(VC.FX.SPATIAL_ENABLE.id, 0x08B1)
        XCTAssertEqual(VC.FX.SPATIAL_MODE.id, 0x08B2)
        XCTAssertEqual(VC.FX.SPATIAL_PAIRS.id, 0x08B3)
        XCTAssertEqual(VC.FX.SPATIAL_WIDTH.id, 0x08B4)
        XCTAssertEqual(VC.FX.SPATIAL_TRIM.id, 0x08BA)
    }

    func testLayout() {
        XCTAssertEqual(SPATIAL_CONFIG_SIZE, 32)
        XCTAssertEqual(BULK_SPATIAL_OFFSET, 5880)
        XCTAssertEqual(SPATIAL_MODE_WIDTH, 0)
        XCTAssertEqual(SPATIAL_MODE_XTC, 1)
    }

    /// Spec §8.2: three bytes, a reserved byte, then seven floats.
    func testPacketRoundTrip() {
        var c = SpatialConfig()
        c.enabled = true; c.mode = SPATIAL_MODE_XTC; c.pairMask = 0x05
        c.widthPct = 140; c.bassWidthPct = 160; c.shelfHz = 650
        c.spanDeg = 12.5; c.attenDB = 4; c.midPct = 60; c.trimDB = -3
        let p = c.packet
        XCTAssertEqual(p.count, 32)
        XCTAssertEqual(Array(p.prefix(4)), [1, 1, 0x05, 0])
        func f(_ o: Int) -> Float { p.withUnsafeBytes { $0.load(fromByteOffset: o, as: Float.self) } }
        XCTAssertEqual([f(4), f(8), f(12), f(16), f(20), f(24), f(28)], [140, 160, 650, 12.5, 4, 60, -3])
        XCTAssertEqual(SpatialConfig(packet: p), c)

        // At an offset inside a bulk image.
        var bulk = Data(count: Int(BULK_PARAMS_SIZE))
        bulk.replaceSubrange(BULK_SPATIAL_OFFSET..<BULK_SPATIAL_OFFSET + 32, with: p)
        XCTAssertEqual(SpatialConfig(packet: bulk, at: BULK_SPATIAL_OFFSET), c)
    }

    func testDefaultsMatchFirmware() {
        let c = SpatialConfig()
        XCTAssertFalse(c.enabled)
        XCTAssertEqual(c.mode, SPATIAL_MODE_WIDTH)
        XCTAssertEqual(c.pairMask, 0x01)
        XCTAssertEqual(c.widthPct, 125)
        XCTAssertEqual(c.bassWidthPct, 150)
        XCTAssertEqual(c.shelfHz, 700)
        XCTAssertEqual(c.spanDeg, 10)
        XCTAssertEqual(c.attenDB, 3)
        XCTAssertEqual(c.midPct, 100)
        XCTAssertEqual(c.trimDB, 0)
    }

    /// Spec §4: an unknown mode from newer firmware loads as width, stage off.
    func testUnknownModeLoadsOff() {
        var c = SpatialConfig(); c.enabled = true
        var p = c.packet
        p[1] = 7
        let d = SpatialConfig(packet: p)
        XCTAssertFalse(d.enabled)
        XCTAssertEqual(d.mode, SPATIAL_MODE_WIDTH)
    }

    func testPresetBlockClampsAndRoundTrips() throws {
        var c = SpatialConfig(); c.enabled = true; c.mode = SPATIAL_MODE_XTC; c.spanDeg = 22
        let data = try JSONEncoder().encode(PresetDocument.SpatialBlock(c))
        let back = try JSONDecoder().decode(PresetDocument.SpatialBlock.self, from: data)
        XCTAssertEqual(back.config, c)

        let wild = #"{"enabled": true, "mode": 1, "widthPct": 400, "spanDeg": 2, "trimDb": 6}"#
        let w = try JSONDecoder().decode(PresetDocument.SpatialBlock.self, from: Data(wild.utf8)).config
        XCTAssertEqual(w.widthPct, 200)
        XCTAssertEqual(w.spanDeg, 5)
        XCTAssertEqual(w.trimDB, 0)
        XCTAssertEqual(w.attenDB, SPATIAL_DEFAULT_ATTEN, "absent keys take the default")
    }

    func testParametersMirrorConfig() {
        let s = SpatialParameters()
        var c = SpatialConfig(); c.mode = SPATIAL_MODE_XTC; c.pairMask = 3; c.midPct = 40
        s.load(c)
        XCTAssertEqual(s.config(enabled: false), c)
    }

    // MARK: - Live device

    /// The whole-section GET matches the bulk image, and a SET round-trips.
    func testConfigRoundTrip() throws {
        let usb = try HardwareTest.requireDevice()
        guard let orig = usb.getData(VC.FX.SPATIAL_CONFIG, length: 32), orig.count == 32 else {
            throw XCTSkip("Firmware predates the spatializer (wire format < V36).")
        }
        defer { usb.send(VC.FX.SPATIAL_CONFIG, data: orig) }

        if let all = usb.getData(VC.STORE.ALL_PARAMS, length: BULK_PARAMS_SIZE), Int(all[0]) == WIRE_FORMAT_VERSION {
            XCTAssertEqual(Data(all[BULK_SPATIAL_OFFSET..<BULK_SPATIAL_OFFSET + 32]), orig)
        }

        var c = SpatialConfig(packet: orig)
        c.mode = SPATIAL_MODE_XTC; c.spanDeg = 17; c.midPct = 55; c.pairMask = 0x01
        usb.send(VC.FX.SPATIAL_CONFIG, data: c.packet)
        HardwareTest.settle()
        let back = try XCTUnwrap(usb.getData(VC.FX.SPATIAL_CONFIG, length: 32))
        XCTAssertEqual(SpatialConfig(packet: back), c)
    }

    /// A single-parameter SET stores the clamped value (commands.md rule 14).
    func testWidthClamps() throws {
        let usb = try HardwareTest.requireDevice()
        guard let orig = usb.getData(VC.FX.SPATIAL_WIDTH, length: 4), orig.count == 4 else {
            throw XCTSkip("Firmware predates the spatializer.")
        }
        defer { usb.send(VC.FX.SPATIAL_WIDTH, data: orig) }
        var v: Float = 250
        usb.send(VC.FX.SPATIAL_WIDTH, data: Data(bytes: &v, count: 4))
        HardwareTest.settle()
        XCTAssertEqual(HardwareTest.readFloat(usb, VC.FX.SPATIAL_WIDTH), 200)
    }
}
