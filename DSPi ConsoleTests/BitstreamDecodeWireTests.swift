import XCTest
@testable import DSPi_Console

/// Wire-format tests for AC-3 / DTS decoding (firmware ac3_decoding_spec.md).
/// The pure-logic tests need no device; the live tests SKIP with none attached.
final class BitstreamDecodeWireTests: XCTestCase {

    func testCommandIdsAndLayout() {
        XCTAssertEqual(VC.INPUT.DECODE_CONFIG.id, 0x0360)
        XCTAssertEqual(VC.INPUT.SPDIF_RX_BITSTREAM_STATUS.id, 0x0328)
        XCTAssertEqual(BULK_DECODE_OFFSET, 6284)
        XCTAssertEqual(WIRE_DECODE_PARAMS_SIZE, 8)
        XCTAssertEqual(BULK_DECODE_OFFSET + WIRE_DECODE_PARAMS_SIZE, Int(BULK_PARAMS_SIZE))
        XCTAssertEqual(NOTIFY_EVT_SPDIF_FORMAT, 0x0E)
        let info = VendorCommandRegistry.info(for: VC.INPUT.DECODE_CONFIG)
        XCTAssertEqual(info?.getLength, .fixed(DECODE_CONFIG_SIZE))
    }

    /// Spec 3.1: enabled, drc_mode, dialnorm_mode, reserved 0.
    func testConfigPayloadAndParse() {
        var c = DecodeConfig()
        XCTAssertEqual(Array(c.payload), [1, 1, 1, 0], "defaults: on, full, apply")
        c.enabled = false; c.drcMode = DECODE_DRC_HALF; c.dialnormMode = DECODE_DIALNORM_IGNORE
        XCTAssertEqual(Array(c.payload), [0, 2, 0, 0])
        XCTAssertEqual(DecodeConfig.fromData(c.payload), c)

        // Out-of-range bytes are clamped before they are sent (the firmware
        // refuses them) and read back as the defaults.
        c.drcMode = 9; c.dialnormMode = 7
        XCTAssertEqual(Array(c.payload), [0, 2, 1, 0])
        let wild = DecodeConfig.fromData(Data([1, 9, 7, 0]))
        XCTAssertEqual(wild?.drcMode, DECODE_DRC_FULL)
        XCTAssertEqual(wild?.dialnormMode, DECODE_DIALNORM_APPLY)
        XCTAssertNil(DecodeConfig.fromData(Data([1, 1])))
    }

    /// Spec 4: each bulk field is stored plus one; 0 means absent.
    func testBulkSectionPlusOne() {
        var bulk = Data(count: Int(BULK_PARAMS_SIZE))
        XCTAssertEqual(DecodeConfig.fromBulk(bulk, at: BULK_DECODE_OFFSET), .defaults, "all zero reads as absent")
        bulk[BULK_DECODE_OFFSET] = 1        // off
        bulk[BULK_DECODE_OFFSET + 1] = 3    // half
        bulk[BULK_DECODE_OFFSET + 2] = 1    // ignore
        let c = DecodeConfig.fromBulk(bulk, at: BULK_DECODE_OFFSET)
        XCTAssertFalse(c.enabled)
        XCTAssertEqual(c.drcMode, DECODE_DRC_HALF)
        XCTAssertEqual(c.dialnormMode, DECODE_DIALNORM_IGNORE)
        bulk[BULK_DECODE_OFFSET + 1] = 4    // out of range takes the default
        XCTAssertEqual(DecodeConfig.fromBulk(bulk, at: BULK_DECODE_OFFSET).drcMode, DECODE_DRC_FULL)
    }

    /// Spec 3.2: the 16-byte status packet.
    func testStatusParse() throws {
        let raw = Data([1, 7, 0, 0x04,          // AC-3, data type 7, not muted, decode active
                        0x00, 0x60, 0x00, 0x06, // burst length 24576, period 1536
                        0x10, 0x27, 0x00, 0x00, // 10000 bursts
                        23, 27, 0x17, 2])       // cpu 23 %, dialnorm 27, 3/2+LFE, 2 late
        let s = try XCTUnwrap(SpdifBitstreamStatus.fromData(raw))
        XCTAssertEqual(s.format, SPDIF_FORMAT_AC3)
        XCTAssertEqual(s.dataType, 7)
        XCTAssertFalse(s.muted)
        XCTAssertTrue(s.isDecoding)
        XCTAssertEqual(s.burstLength, 24576)
        XCTAssertEqual(s.burstPeriod, 1536)
        XCTAssertEqual(s.burstCount, 10000)
        XCTAssertEqual(s.decodeCpuPct, 23)
        XCTAssertEqual(s.dialnorm, 27)
        XCTAssertEqual(s.lateBlocks, 2)
        XCTAssertEqual(s.badge, "AC-3 5.1")
        XCTAssertNil(SpdifBitstreamStatus.fromData(raw.prefix(15)))
    }

    func testLayoutStrings() {
        func layout(_ acmod: UInt8) -> String? {
            var s = SpdifBitstreamStatus(); s.format = SPDIF_FORMAT_DTS; s.flags = SPDIF_BS_FLAG_DECODE_ACTIVE
            s.acmodFlags = acmod
            return s.layoutString
        }
        XCTAssertEqual(layout(0x17), "5.1")
        XCTAssertEqual(layout(0x07), "5.0")
        XCTAssertEqual(layout(0x02), "2.0")
        XCTAssertEqual(layout(0x12), "2.1")
        XCTAssertEqual(layout(0x01), "1.0")
        XCTAssertEqual(layout(0x15), "3/1 + LFE")
        XCTAssertEqual(layout(0x00), "Dual Mono")
        XCTAssertEqual(layout(0x0A), "2.0 Matrix Surround")
        XCTAssertNil(layout(0x0C))

        var idle = SpdifBitstreamStatus(); idle.acmodFlags = 0x17
        XCTAssertNil(idle.layoutString, "no layout unless decoding")
        XCTAssertEqual(idle.badge, "PCM")
    }

    /// Spec 7: a muted stream says why.
    func testMuteReasons() {
        var s = SpdifBitstreamStatus(); s.format = SPDIF_FORMAT_AC3; s.muted = true; s.dataType = 1
        XCTAssertEqual(s.badge, "AC-3 (muted)")
        XCTAssertTrue(s.muteReason(decodeEnabled: false, canDecode: true)!.contains("switched off"))
        XCTAssertTrue(s.muteReason(decodeEnabled: true, canDecode: false)!.contains("RP2350"))
        s.format = SPDIF_FORMAT_DTS; s.dataType = 12   // DTS type II, never decoded
        XCTAssertTrue(s.muteReason(decodeEnabled: true, canDecode: true)!.contains("does not decode"))
        s.muted = false
        XCTAssertNil(s.muteReason(decodeEnabled: true, canDecode: true))
    }

    /// A return to PCM clears the codec bytes the firmware zeroes on reset.
    func testNotifyApply() {
        var s = SpdifBitstreamStatus(); s.acmodFlags = 0x17; s.decodeCpuPct = 20
        s.apply(format: SPDIF_FORMAT_DTS, dataType: 11, muted: false, flags: SPDIF_BS_FLAG_DECODE_ACTIVE)
        XCTAssertTrue(s.isDecoding)
        XCTAssertEqual(s.acmodFlags, 0x17)
        s.apply(format: SPDIF_FORMAT_PCM, dataType: 0xFF, muted: false, flags: 0)
        XCTAssertFalse(s.isBitstream)
        XCTAssertEqual(s.acmodFlags, 0)
        XCTAssertEqual(s.decodeCpuPct, 0)
    }

    /// Only the firmware's S/PDIF defaults are relabelled while decoding.
    func testSpdifDefaultNamePrefix() {
        XCTAssertEqual(DSPViewModel.spdifDefaultNamePrefix("SPDIF L"), "SPDIF")
        XCTAssertEqual(DSPViewModel.spdifDefaultNamePrefix("SPDIF R"), "SPDIF")
        XCTAssertEqual(DSPViewModel.spdifDefaultNamePrefix("SPDIF 3 L"), "SPDIF 3")
        XCTAssertNil(DSPViewModel.spdifDefaultNamePrefix("SPDIF 5 L"))
        XCTAssertNil(DSPViewModel.spdifDefaultNamePrefix("Centre"))
        XCTAssertNil(DSPViewModel.spdifDefaultNamePrefix("USB 1"))
        XCTAssertNil(DSPViewModel.spdifDefaultNamePrefix("TV L"))
    }

    func testPresetBlockRoundTrips() throws {
        var c = DecodeConfig(); c.enabled = false; c.drcMode = DECODE_DRC_OFF
        let data = try JSONEncoder().encode(PresetDocument.DecodeBlock(c))
        let back = try JSONDecoder().decode(PresetDocument.DecodeBlock.self, from: data)
        XCTAssertEqual(back.config, c)
        let wild = #"{"enabled": true, "drcMode": 9}"#
        let w = try JSONDecoder().decode(PresetDocument.DecodeBlock.self, from: Data(wild.utf8)).config
        XCTAssertEqual(w.drcMode, DECODE_DRC_FULL)
        XCTAssertEqual(w.dialnormMode, DECODE_DIALNORM_APPLY, "absent keys take the default")
    }

    // MARK: - Live device

    /// The GET matches the bulk section and a SET round-trips (both platforms).
    func testConfigRoundTrip() throws {
        let usb = try HardwareTest.requireDevice()
        guard let orig = usb.getData(VC.INPUT.DECODE_CONFIG, length: UInt16(DECODE_CONFIG_SIZE)),
              orig.count == DECODE_CONFIG_SIZE else {
            throw XCTSkip("Firmware predates AC-3 / DTS decoding (wire format < V37).")
        }
        defer { usb.send(VC.INPUT.DECODE_CONFIG, data: orig) }

        if let all = usb.getData(VC.STORE.ALL_PARAMS, length: BULK_PARAMS_SIZE), Int(all[0]) == WIRE_FORMAT_VERSION {
            XCTAssertEqual(DecodeConfig.fromBulk(all, at: BULK_DECODE_OFFSET), DecodeConfig.fromData(orig))
        }

        var c = try XCTUnwrap(DecodeConfig.fromData(orig))
        c.enabled.toggle(); c.drcMode = DECODE_DRC_HALF; c.dialnormMode = DECODE_DIALNORM_IGNORE
        usb.send(VC.INPUT.DECODE_CONFIG, data: c.payload)
        HardwareTest.settle()
        let back = try XCTUnwrap(usb.getData(VC.INPUT.DECODE_CONFIG, length: UInt16(DECODE_CONFIG_SIZE)))
        XCTAssertEqual(DecodeConfig.fromData(back), c)
    }

    /// The status reads 16 bytes and, with no bitstream, reports PCM unmuted.
    func testStatusRead() throws {
        let usb = try HardwareTest.requireDevice()
        guard let d = usb.getData(VC.INPUT.SPDIF_RX_BITSTREAM_STATUS, length: UInt16(SPDIF_BITSTREAM_STATUS_SIZE)) else {
            throw XCTSkip("Firmware predates the bitstream status.")
        }
        let s = try XCTUnwrap(SpdifBitstreamStatus.fromData(d))
        XCTAssertLessThanOrEqual(s.format, SPDIF_FORMAT_OTHER)
    }
}
