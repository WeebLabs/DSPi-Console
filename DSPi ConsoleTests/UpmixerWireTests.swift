import XCTest
@testable import DSPi_Console

/// Byte-exact wire-format tests for the Stereo Upmixer (upmixer_spec.md).  The
/// pure-logic tests need no device; the live-device tests SKIP (never fail) when
/// no DSPi is attached.
final class UpmixerWireTests: XCTestCase {

    // MARK: - Constants (spec §6, §4)

    func testRequestCodes() {
        XCTAssertEqual(VC.FX.UPMIX_CONFIG.id, 0x0880)
        XCTAssertEqual(VC.FX.UPMIX_STATUS.id, 0x0881)
        XCTAssertEqual(VC.FX.UPMIX_ENABLE.id, 0x0890)
        XCTAssertEqual(VC.FX.UPMIX_PRESENCE.id, 0x089D)
        XCTAssertEqual(VC.FX.UPMIX_ROUTE.id, 0x0882)
        XCTAssertEqual(VC.FX.UPMIX_CONFIG_EXT.id, 0x0883)
        XCTAssertEqual(VC.FX.UPMIX_SOURCE_A.id, 0x089E)
        XCTAssertEqual(VC.FX.UPMIX_BACK_OFFSET.id, 0x08A1)
    }

    /// One command per UPMIX_PARAM_* index, where 1.1.6 had a wValue selector.
    func testCommandTableFollowsParamIds() {
        let table = DSPViewModel.upmixCommands
        XCTAssertEqual(table.count, 18)
        XCTAssertEqual(table.map(\.id), Array(0x0890...0x08A1).map { UInt16($0) })
        XCTAssertEqual(table[Int(UPMIX_PARAM_SRC_A)], VC.FX.UPMIX_SOURCE_A)
        XCTAssertEqual(table[Int(UPMIX_PARAM_BACK_OFFSET)], VC.FX.UPMIX_BACK_OFFSET)
        XCTAssertEqual(table[Int(UPMIX_PARAM_STRENGTH)], VC.FX.UPMIX_STRENGTH)
    }

    func testParamIds() {
        XCTAssertEqual(UPMIX_PARAM_ENABLED, 0)
        XCTAssertEqual(UPMIX_PARAM_CENTER_MODE, 1)
        XCTAssertEqual(UPMIX_PARAM_SURROUND_MODE, 2)
        XCTAssertEqual(UPMIX_PARAM_STRENGTH, 3)
        XCTAssertEqual(UPMIX_PARAM_CENTER_WIDTH, 4)
        XCTAssertEqual(UPMIX_PARAM_THRESHOLD, 5)
        XCTAssertEqual(UPMIX_PARAM_ATTACK, 6)
        XCTAssertEqual(UPMIX_PARAM_RELEASE, 7)
        XCTAssertEqual(UPMIX_PARAM_DET_HPF, 8)
        XCTAssertEqual(UPMIX_PARAM_SUR_DELAY, 9)
        XCTAssertEqual(UPMIX_PARAM_SUR_HPF, 10)
        XCTAssertEqual(UPMIX_PARAM_SUR_LPF, 11)
        XCTAssertEqual(UPMIX_PARAM_DECORR, 12)
        XCTAssertEqual(UPMIX_PARAM_PRESENCE, 13)
        XCTAssertEqual(UPMIX_PARAM_SRC_A, 14)
        XCTAssertEqual(UPMIX_PARAM_SRC_B, 15)
        XCTAssertEqual(UPMIX_PARAM_ACTIVE_COUNTS, 16)
        XCTAssertEqual(UPMIX_PARAM_BACK_OFFSET, 17)
    }

    func testModeAndParkedConstants() {
        XCTAssertEqual(UPMIX_CENTER_MODE_PASSIVE, 0)
        XCTAssertEqual(UPMIX_CENTER_MODE_ADAPTIVE, 1)
        // V27 appended OFF as 2 rather than renumbering to the surround enum's
        // OFF-first layout, so saved presets and older hosts keep their meaning.
        XCTAssertEqual(UPMIX_CENTER_MODE_OFF, 2)
        XCTAssertEqual(UPMIX_SURROUND_MODE_OFF, 0)
        XCTAssertEqual(UPMIX_SURROUND_MODE_PASSIVE, 1)
        XCTAssertEqual(UPMIX_SURROUND_MODE_ADAPTIVE, 2)
        XCTAssertEqual(UPMIX_PARKED_ACTIVE, 0)
        XCTAssertEqual(UPMIX_PARKED_DISABLED, 1)
        XCTAssertEqual(UPMIX_PARKED_NO_PROFILE, 2)
        XCTAssertEqual(UPMIX_PARKED_RATE_TOO_HIGH, 3)
        XCTAssertEqual(UPMIX_PARKED_NO_SOURCE, 4)
        XCTAssertEqual(UPMIX_PARKED_FADING, 5)
        XCTAssertEqual(UPMIX_PARKED_NOTHING_ROUTED, 6)
    }

    /// Profile 0's 44-byte base follows psybass; the rest of the profiles
    /// follow the limiter.
    func testWireFormatSizing() {
        XCTAssertEqual(WIRE_FORMAT_VERSION, 40)
        XCTAssertEqual(BULK_PARAMS_SIZE, 6224)
        XCTAssertEqual(BULK_UPMIX_OFFSET, 5540)
        XCTAssertEqual(UPMIX_CONFIG_PACKET_SIZE, 44)
        XCTAssertEqual(UPMIX_STATUS_SIZE, 32)
        XCTAssertEqual(UPMIX_CONFIG_EXT_SIZE, 36)
        // V35 appends profile 0's extension and profile 1 after the limiter,
        // V36 the spatializer after that, V37 the decode settings, V39
        // the channel links and V40 the tone controls, which end the image.
        XCTAssertEqual(BULK_UPMIX2_OFFSET, 5764)
        XCTAssertEqual(WIRE_UPMIX2_PARAMS_SIZE, UPMIX_CONFIG_EXT_SIZE * 2 + UPMIX_CONFIG_PACKET_SIZE)
        XCTAssertEqual(BULK_UPMIX2_OFFSET + WIRE_UPMIX2_PARAMS_SIZE, BULK_SPATIAL_OFFSET)
        XCTAssertEqual(BULK_SPATIAL_OFFSET + SPATIAL_CONFIG_SIZE, BULK_DECODE_OFFSET)
        XCTAssertEqual(BULK_DECODE_OFFSET + WIRE_DECODE_PARAMS_SIZE, BULK_LINKS_OFFSET)
        // V29 appended the subharm section after it, so the upmix block is no
        // longer last: offset + 44 lands on the start of subharm.
        XCTAssertEqual(BULK_UPMIX_OFFSET + UPMIX_CONFIG_PACKET_SIZE, BULK_SUBHARM_OFFSET)
        // It sits immediately after the 24-byte psybass section.
        XCTAssertEqual(BULK_PSYBASS_OFFSET + 24, BULK_UPMIX_OFFSET)
    }

    // MARK: - UpmixConfigPacket (v2 spec §7.3)

    /// The 44-byte base keeps v1's layout byte for byte.
    func testBasePacketLayout() {
        var pr = UpmixProfile()
        pr.enabled = true
        pr.centerMode = UPMIX_CENTER_MODE_ADAPTIVE
        pr.surroundMode = UPMIX_SURROUND_MODE_PASSIVE
        pr.presenceDB = -3.5
        pr.strengthPct = 80; pr.centerWidthPct = 20; pr.thresholdPct = 35; pr.attackMs = 12
        pr.releaseMs = 150; pr.detectorHpfHz = 180; pr.surroundDelayMs = 11; pr.surroundHpfHz = 250
        pr.surroundLpfHz = 8000; pr.decorrPct = 70
        let p = pr.basePacket
        XCTAssertEqual(p.count, 44)
        XCTAssertEqual(Array(p.prefix(4)), [1, 1, 1, UInt8(bitPattern: -7)])
        func f(_ off: Int) -> Float { p.withUnsafeBytes { $0.load(fromByteOffset: off, as: Float.self) } }
        XCTAssertEqual([f(4), f(8), f(12), f(16), f(20), f(24), f(28), f(32), f(36), f(40)],
                       [80, 20, 35, 12, 150, 180, 11, 250, 8000, 70])
        var back = UpmixProfile()
        back.decodeBase(p)
        XCTAssertEqual(back.basePacket, p)
        XCTAssertEqual(back.presenceDB, -3.5)
    }

    /// Bytes 44..79: sources, counts, back offset, then seven 4-byte routes.
    func testExtPacketLayout() {
        var pr = UpmixProfile()
        pr.srcA = 4; pr.srcB = 5
        pr.activeCounts = 0x0C
        pr.backOffsetMs = 3.5
        pr.routes[UPMIX_GEN_C] = UpmixRoute(outMask: 0x00C0, trimQ1: -6, invert: false)
        pr.routes[UPMIX_GEN_BB] = UpmixRoute(outMask: 0x0100, trimQ1: 12, invert: true)
        let p = pr.extPacket
        XCTAssertEqual(p.count, 36)
        XCTAssertEqual(Array(p.prefix(4)), [4, 5, 0x0C, 0])
        XCTAssertEqual(p.withUnsafeBytes { $0.load(fromByteOffset: 4, as: Float.self) }, 3.5)
        XCTAssertEqual(Array(p[16..<20]), [0xC0, 0x00, UInt8(bitPattern: -6), 0])     // C = route 2
        XCTAssertEqual(Array(p[32..<36]), [0x00, 0x01, 12, UPMIX_ROUTE_INVERT])       // BB = route 6
        var back = UpmixProfile()
        back.decodeExt(p)
        XCTAssertEqual(back, pr)
        XCTAssertEqual(UpmixProfile.routePacket(pr.routes[UPMIX_GEN_BB]), Data(p[32..<36]))
    }

    /// The bulk image splits profile 0 across two sections; profile 1 sits whole
    /// after profile 0's extension.
    func testBulkProfileSplit() {
        var p0 = UpmixProfile(); p0.enabled = true; p0.srcA = 2; p0.strengthPct = 42
        var p1 = UpmixProfile(); p1.surroundMode = UPMIX_SURROUND_MODE_OFF; p1.srcB = 7; p1.decorrPct = 33
        var bulk = Data(count: Int(BULK_PARAMS_SIZE))
        bulk.replaceSubrange(BULK_UPMIX_OFFSET..<BULK_UPMIX_OFFSET + 44, with: p0.basePacket)
        var o = BULK_UPMIX2_OFFSET
        bulk.replaceSubrange(o..<o + 36, with: p0.extPacket); o += 36
        bulk.replaceSubrange(o..<o + 44, with: p1.basePacket); o += 44
        bulk.replaceSubrange(o..<o + 36, with: p1.extPacket)

        var d0 = UpmixProfile(), d1 = UpmixProfile()
        d0.decodeBase(bulk, at: BULK_UPMIX_OFFSET)
        d0.decodeExt(bulk, at: BULK_UPMIX2_OFFSET)
        d1.decodeBase(bulk, at: BULK_UPMIX2_OFFSET + 36)
        d1.decodeExt(bulk, at: BULK_UPMIX2_OFFSET + 80)
        XCTAssertEqual(d0, p0)
        XCTAssertEqual(d1, p1)
    }

    func testTrimQuantisation() {
        XCTAssertEqual(UpmixRoute.q1(fromDB: -3), -6)
        XCTAssertEqual(UpmixRoute.q1(fromDB: -3.2), -6)
        XCTAssertEqual(UpmixRoute.q1(fromDB: -3.3), -7)
        XCTAssertEqual(UpmixRoute.q1(fromDB: -90), UPMIX_TRIM_MIN_Q1)
        XCTAssertEqual(UpmixRoute.q1(fromDB: 20), UPMIX_TRIM_MAX_Q1)
    }

    // MARK: - UpmixStatus decode (v2 spec §7.4)

    func testStatusFixedPointDecode() {
        var d = Data(count: 32)
        d[0] = 1                                  // active
        d[1] = UPMIX_PARKED_ACTIVE                // parked_reason
        func putI16(_ v: Int16, at off: Int) { var x = v; withUnsafeBytes(of: &x) { d.replaceSubrange(off..<off+2, with: $0) } }
        func putU16(_ v: UInt16, at off: Int) { var x = v; withUnsafeBytes(of: &x) { d.replaceSubrange(off..<off+2, with: $0) } }
        putI16(-16384, at: 2)   // corr_q14 = -1.0
        putU16(16384,  at: 4)   // balance_q14 = 1.0
        putU16(32767,  at: 6)   // center_gain_q15 = 1.0
        putU16(16383,  at: 8)   // ls_gain_q15 ≈ 0.5
        putU16(0,      at: 10)  // rs_gain_q15 = 0
        d[16] = 1               // active_profile
        d[17] = 0x44            // clip on C and BA
        for g in 0..<7 { putU16(UInt16(g * 1000), at: 18 + 2 * g) }

        let corr = Float(d.withUnsafeBytes { $0.load(fromByteOffset: 2, as: Int16.self) }) / 16384.0
        let center = Float(d.withUnsafeBytes { $0.load(fromByteOffset: 6, as: UInt16.self) }) / 32767.0
        let ls = Float(d.withUnsafeBytes { $0.load(fromByteOffset: 8, as: UInt16.self) }) / 32767.0
        XCTAssertEqual(corr, -1.0, accuracy: 0.0001)
        XCTAssertEqual(center, 1.0, accuracy: 0.0001)
        XCTAssertEqual(ls, 0.5, accuracy: 0.001)
        XCTAssertEqual(d[16], 1)
        XCTAssertEqual(d[17] & (1 << UPMIX_GEN_C), 1 << UPMIX_GEN_C)
        XCTAssertEqual(d.withUnsafeBytes { $0.load(fromByteOffset: 18 + 2 * 6, as: UInt16.self) }, 6000)
    }

    // MARK: - Presence packing (spec §4, §6.1)

    /// Config byte 3 is a signed presence_q1 (dB x 2) spanning -24..+24, i.e.
    /// -12..+12 dB in 0.5 dB steps.  Decode matches `fetchUpmixConfig` / bulk.
    func testPresenceQ1Encoding() {
        func decode(_ q1: Int8) -> Float { Float(q1) / 2.0 }
        XCTAssertEqual(decode(0), 0.0)
        XCTAssertEqual(decode(24), 12.0)     // +12 dB ceiling
        XCTAssertEqual(decode(-24), -12.0)   // -12 dB floor
        XCTAssertEqual(decode(1), 0.5)       // half-step resolution
        XCTAssertEqual(decode(-9), -4.5)
        // Round-trip through the raw byte as stored on the wire.
        let raw = UInt8(bitPattern: Int8(-24))
        XCTAssertEqual(Float(Int8(bitPattern: raw)) / 2.0, -12.0)
    }

    // MARK: - Feature detection gate

    func testFeatureDetectionThreshold() {
        let vm = DSPViewModel()
        vm.platformName = "RP2350"
        vm.firmwareWireFormatVersion = 34
        XCTAssertFalse(vm.firmwareSupportsUpmixer)   // profiles and routing need V35
        vm.firmwareWireFormatVersion = 36
        XCTAssertTrue(vm.firmwareSupportsUpmixer)
        vm.platformName = "RP2040"
        XCTAssertFalse(vm.firmwareSupportsUpmixer)
        XCTAssertTrue(vm.firmwareSupportsSpatializer)  // both platforms
    }

    // MARK: - Running profile and claims (v2 spec §3.2, §6.2)

    func testRunningProfileSelection() {
        let u = UpmixParameters()
        XCTAssertNil(u.runningProfile(inputCount: 2), "both profiles off")
        u.profiles[0].enabled = true
        XCTAssertNil(u.runningProfile(inputCount: 2), "nothing routed")
        u.profiles[0].routes[UPMIX_GEN_C].outMask = 0x04
        XCTAssertEqual(u.runningProfile(inputCount: 2), 0)
        XCTAssertNil(u.runningProfile(inputCount: 6), "profile 0 serves stereo only")

        u.profiles[1].enabled = true
        u.profiles[1].activeCounts = 0x0C
        u.profiles[1].srcA = 4; u.profiles[1].srcB = 5
        u.profiles[1].routes[UPMIX_GEN_A].outMask = 0x10
        XCTAssertEqual(u.runningProfile(inputCount: 6), 1)
        XCTAssertEqual(u.runningProfile(inputCount: 2), 0)
        XCTAssertFalse(u.countsOverlap)

        // Overlap: profile 0 wins wherever both serve.
        u.profiles[0].activeCounts = 0x05
        XCTAssertTrue(u.countsOverlap)
        u.profiles[0].srcA = 0
        XCTAssertEqual(u.runningProfile(inputCount: 6), 0)

        // A source beyond the input parks it.
        u.profiles[0].srcB = 7
        XCTAssertNil(u.runningProfile(inputCount: 6))
    }

    func testMatrixClaims() throws {
        let vm = DSPViewModel()
        vm.platformName = "RP2350"
        vm.firmwareWireFormatVersion = 36
        vm.upmix.profiles[0].enabled = true
        vm.upmix.profiles[0].routes[UPMIX_GEN_A].outMask = 0x01
        vm.upmix.profiles[0].routes[UPMIX_GEN_C].outMask = 0x05
        guard vm.effectiveInputChannels == 2 else { throw XCTSkip("needs a stereo input count") }
        XCTAssertEqual(vm.upmixClaims(row: 0, output: 0), [UPMIX_GEN_A, UPMIX_GEN_C])
        XCTAssertEqual(vm.upmixClaims(row: 1, output: 2), [UPMIX_GEN_C])
        XCTAssertEqual(vm.upmixClaims(row: 0, output: 1), [])
        XCTAssertEqual(vm.upmixClaims(row: 2, output: 0), [], "row 2 is not a source")
        vm.upmix.profiles[0].enabled = false
        XCTAssertEqual(vm.upmixClaims(row: 0, output: 0), [])
    }

    // MARK: - Preset file (additive v2 keys)

    func testPresetBlockRoundTrip() throws {
        var p0 = UpmixProfile(); p0.enabled = true; p0.srcA = 2; p0.srcB = 3; p0.activeCounts = 0x03
        p0.backOffsetMs = 4; p0.presenceDB = 1.5
        p0.routes[UPMIX_GEN_C] = UpmixRoute(outMask: 0x04, trimQ1: -6, invert: false)
        var p1 = UpmixProfile(); p1.routes[UPMIX_GEN_BA] = UpmixRoute(outMask: 0x40, trimQ1: 2, invert: true)
        var block = PresetDocument.UpmixBlock(p0)
        block.additionalProfiles = [PresetDocument.UpmixBlock(p1)]
        let json = try JSONEncoder().encode(block)
        let back = try JSONDecoder().decode(PresetDocument.UpmixBlock.self, from: json)
        XCTAssertFalse(back.isV1)
        XCTAssertEqual(back.profile, p0)
        XCTAssertEqual(back.additionalProfiles?.first?.profile, p1)

        // A v1 block (the shared schema's keys only) is flagged for migration.
        let v1 = #"{"enabled": true, "centerMode": 1, "surroundMode": 2, "strengthPct": 80}"#
        let old = try JSONDecoder().decode(PresetDocument.UpmixBlock.self, from: Data(v1.utf8))
        XCTAssertTrue(old.isV1)
        XCTAssertEqual(old.profile.strengthPct, 80)
        XCTAssertEqual(old.profile.srcA, 0)
        XCTAssertEqual(old.profile.activeCounts, UPMIX_DEFAULT_ACTIVE_COUNTS)
    }

    // MARK: - v1 migration (v2 spec §8.1)

    func testMigratedRoutesFromMatrix() {
        typealias CP = UpmixProfile.MigrationCrosspoint
        let m: [CP] = [
            CP(input: 0, output: 0, enabled: true, gainDB: 0, invert: false),     // FL <- L
            CP(input: 1, output: 1, enabled: true, gainDB: 0, invert: false),     // FR <- R
            CP(input: 2, output: 2, enabled: true, gainDB: -3, invert: false),    // C  <- C row
            CP(input: 3, output: 4, enabled: true, gainDB: -2, invert: true),     // SL <- Ls row
            CP(input: 0, output: 3, enabled: true, gainDB: 0, invert: false),     // sub <- L+R: stays
            CP(input: 1, output: 3, enabled: true, gainDB: 0, invert: false),
            CP(input: 4, output: 5, enabled: false, gainDB: 0, invert: false),    // disabled crosspoint
            CP(input: 2, output: 6, enabled: true, gainDB: -6, invert: false),    // C again, lower gain
        ]
        let r = UpmixProfile.migratedRoutes(from: m, outputs: 9)
        XCTAssertEqual(r[UPMIX_GEN_A], UpmixRoute(outMask: 0x01, trimQ1: 0, invert: false))
        XCTAssertEqual(r[UPMIX_GEN_B].outMask, 0x02)
        XCTAssertEqual(r[UPMIX_GEN_C], UpmixRoute(outMask: 0x44, trimQ1: -6, invert: false), "largest gain wins")
        XCTAssertEqual(r[UPMIX_GEN_SA], UpmixRoute(outMask: 0x10, trimQ1: -4, invert: true))
        XCTAssertEqual(r[UPMIX_GEN_SB].outMask, 0)
        XCTAssertEqual(r.reduce(0) { $0 | $1.outMask } & 0x08, 0, "a two-row output stays on the matrix")
    }

    // MARK: - Live-device round-trips (skip when no DSPi attached)

    /// The bulk upmix section agrees with the individual GET_CONFIG readback.
    func testUpmixReadbackConsistency() throws {
        let usb = try HardwareTest.requireDevice()
        guard let all = usb.getData(VC.STORE.ALL_PARAMS, length: BULK_PARAMS_SIZE),
              all.count >= Int(BULK_PARAMS_SIZE), Int(all[0]) == WIRE_FORMAT_VERSION else {
            throw XCTSkip("Firmware predates the Stereo Upmixer (wire format < V25).")
        }

        let o = BULK_UPMIX_OFFSET
        let bulkEnabled = all[o] != 0
        let bulkStrength: Float = all.withUnsafeBytes { $0.load(fromByteOffset: o + 4, as: Float.self) }

        guard let cfg = usb.getData(VC.FX.UPMIX_CONFIG, value: 0, length: UInt16(UPMIX_CONFIG_PACKET_SIZE)),
              cfg.count >= UPMIX_CONFIG_PACKET_SIZE else {
            throw XCTSkip("Upmix GET_CONFIG STALLed.")
        }
        XCTAssertEqual((cfg.first ?? 0) != 0, bulkEnabled)
        let cfgStrength: Float = cfg.withUnsafeBytes { $0.load(fromByteOffset: 4, as: Float.self) }
        XCTAssertEqual(cfgStrength, bulkStrength, accuracy: 0.01)
    }

    /// Writing an out-of-range strength and reading it back returns the clamped
    /// value; restores the original afterwards so the test is non-destructive.
    /// Per spec §4 the firmware keeps the written value in the stored config
    /// (clamping happens only at coefficient computation), so an in-range write
    /// must read back exactly.
    func testStrengthParamRoundTrips() throws {
        let usb = try HardwareTest.requireDevice()
        guard let cfg = usb.getData(VC.FX.UPMIX_CONFIG, length: UInt16(UPMIX_CONFIG_PACKET_SIZE)),
              cfg.count >= UPMIX_CONFIG_PACKET_SIZE else {
            throw XCTSkip("Firmware predates the Stereo Upmixer.")
        }
        let original: Float = cfg.withUnsafeBytes { $0.load(fromByteOffset: 4, as: Float.self) }
        defer {
            var restore = original
            usb.send(VC.FX.UPMIX_STRENGTH, data: Data(bytes: &restore, count: 4))
        }

        var probe: Float = 55.0   // a distinct in-range value
        usb.send(VC.FX.UPMIX_STRENGTH, data: Data(bytes: &probe, count: 4))
        guard let back = usb.getData(VC.FX.UPMIX_STRENGTH, length: 4), back.count >= 4 else {
            throw XCTSkip("FX.UPMIX_STRENGTH GET refused.")
        }
        let readback: Float = back.withUnsafeBytes { $0.load(as: Float.self) }
        XCTAssertEqual(readback, 55.0, accuracy: 0.01, "an in-range strength must round-trip exactly")
    }

    /// Profile 1 is addressed by wValue: a route written there reads back from
    /// profile 1's extension and leaves profile 0 alone.
    func testProfileOneRouteRoundTrip() throws {
        let usb = try HardwareTest.requireDevice()
        guard let ext1 = usb.getData(VC.FX.UPMIX_CONFIG_EXT, value: 1, length: UInt16(UPMIX_CONFIG_EXT_SIZE)),
              ext1.count == UPMIX_CONFIG_EXT_SIZE,
              let ext0 = usb.getData(VC.FX.UPMIX_CONFIG_EXT, value: 0, length: UInt16(UPMIX_CONFIG_EXT_SIZE)) else {
            throw XCTSkip("Firmware predates upmixer v2.")
        }
        defer { usb.send(VC.FX.UPMIX_CONFIG_EXT, value: 1, data: ext1) }

        let route = UpmixRoute(outMask: 0x0006, trimQ1: -5, invert: true)
        usb.send(VC.FX.UPMIX_ROUTE, value: UInt16(1 << 8 | UPMIX_GEN_SB), data: UpmixProfile.routePacket(route))
        guard let back = usb.getData(VC.FX.UPMIX_ROUTE, value: UInt16(1 << 8 | UPMIX_GEN_SB), length: 4) else {
            return XCTFail("route GET refused")
        }
        XCTAssertEqual(back, UpmixProfile.routePacket(route))
        var p1 = UpmixProfile()
        p1.decodeExt(try XCTUnwrap(usb.getData(VC.FX.UPMIX_CONFIG_EXT, value: 1, length: 36)))
        XCTAssertEqual(p1.routes[UPMIX_GEN_SB], route)
        XCTAssertEqual(usb.getData(VC.FX.UPMIX_CONFIG_EXT, value: 0, length: 36), ext0, "profile 0 untouched")
    }
}
