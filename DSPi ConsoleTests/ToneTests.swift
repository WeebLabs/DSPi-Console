import SwiftUI
import XCTest
@testable import DSPi_Console

/// Tone controls (wire V40, caps v29 and v30): the response against the figures in the
/// firmware's tone_control_spec.md, the wire bytes, and the state around them.
final class ToneTests: XCTestCase {

    private func db(_ hz: Double, bass: Float = 0, treble: Float = 0, tilt: Float = 0, rate: Double = 48000) -> Double {
        ToneResponse(bassDB: bass, trebleDB: treble, tiltDB: tilt, sampleRate: rate).db(at: hz)
    }

    // MARK: Response

    /// What the firmware's own `tone_design()` gives, from its host build: the cut, then the gain in dB.
    func testMatchesTheFirmware() {
        let hz = [20.0, 60, 150, 630, 2000, 5000, 10000, 20000]
        let cases: [(rate: Double, mode: ToneMode, bass: Float, treble: Float, tilt: Float, level: Double, want: [Double])] = [
            (44100, .standard, 6, 0, 0, -5.991, [0.000, -0.603, -4.785, -5.986, -5.991, -5.991, -5.991, -5.991]),
            (48000, .standard, 0, 6, 0, -6.000, [-6.000, -6.000, -6.000, -5.994, -5.414, -1.137, -0.055, 0.000]),
            (96000, .standard, -9, 12, 0, -11.992, [-20.978, -20.012, -13.881, -11.983, -10.584, -2.617, -0.200, 0.000]),
            (44100, .standard, 0, 0, -12, -11.889, [0.000, -3.770, -6.803, -11.865, -15.947, -19.003, -21.452, -23.749]),
            (48000, .standard, 6, 0, 3, -3.464, [0.000, -0.576, -3.027, -3.373, -2.433, -1.681, -1.063, -0.492]),
            (48000, .standard, -4.5, -7, 5, -0.472, [-9.775, -7.948, -3.603, -0.507, -0.199, -2.467, -3.364, -3.606]),
            (96000, .standard, 12, -12, 12, -2.302, [0.000, -1.390, -3.952, -2.495, -0.989, -2.376, -3.418, -3.805]),
            (44100, .standard, 3, 3, -1.5, -4.446, [0.000, -0.674, -3.167, -4.441, -4.449, -3.066, -2.691, -2.616]),
            (44100, .quad33, 6, 0, 0, -6.757, [-0.049, -1.707, -4.873, -7.003, -6.925, -6.807, -6.782, -6.776]),
            (48000, .quad33, -4, 8, 0, -8.439, [-12.874, -11.816, -9.826, -7.980, -5.326, -1.916, -0.467, 0.000]),
            (48000, .quad33, 12, 12, 0, -13.860, [-0.967, -3.295, -8.766, -14.076, -11.032, -5.402, -1.748, 0.000]),
            (96000, .quad33, 2.5, -9.3, 0, -2.870, [-0.061, -0.630, -1.919, -3.413, -6.544, -10.416, -12.065, -12.644]),
            (48000, .quad33, -12, -12, 0, -0.490, [-13.818, -10.984, -5.491, -0.002, -3.966, -9.609, -12.592, -13.788]),
            (44100, .quad34, 3, 0, 0, -11.814, [-0.006, -7.810, -10.823, -11.739, -11.946, -11.974, -11.978, -11.979]),
            (48000, .quad34, 9, 0, 3, -13.828, [-2.789, -4.286, -11.209, -13.958, -12.259, -11.292, -11.087, -11.036]),
            (48000, .quad34, -3, 0, 0, -0.102, [-5.261, -4.281, -2.026, -0.271, -0.048, -0.008, -0.002, 0.000]),
            (96000, .quad34, -9, 0, -2, 0.000, [-4.416, -3.934, -2.890, -1.334, -1.418, -2.128, -2.337, -2.398]),
            (48000, .quad34, 0, 0, -3, -3.014, [-0.437, 0.000, -0.412, -2.199, -4.546, -5.494, -5.680, -5.726]),
            (48000, .quad34, 4.5, 0, 1.4, -11.731, [-0.020, -7.200, -11.287, -11.853, -10.887, -10.649, -10.610, -10.600]),
        ]
        for c in cases {
            let r = ToneResponse(mode: c.mode, bassDB: c.bass, trebleDB: c.treble, tiltDB: c.tilt, sampleRate: c.rate)
            XCTAssertEqual(r.levelDB, c.level, accuracy: 0.005, "\(c)")
            for (hz, want) in zip(hz, c.want) {
                XCTAssertEqual(r.db(at: hz), want, accuracy: 0.005, "\(c) at \(hz) Hz")
            }
        }
    }

    /// The spec's table in section 2, +6 dB at 48 kHz.
    func testBassAndTrebleShapes() {
        let hz = [20.0, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000]
        let bass = [0, -0.3, -2.7, -5.5, -6.0, -6.0, -6.0, -6.0, -6.0, -6.0]
        let treble = [-6.0, -6.0, -6.0, -6.0, -6.0, -6.0, -5.4, -1.1, -0.1, 0]
        for i in hz.indices {
            XCTAssertEqual(db(hz[i], bass: 6), bass[i], accuracy: 0.06, "bass at \(hz[i])")
            XCTAssertEqual(db(hz[i], treble: 6), treble[i], accuracy: 0.06, "treble at \(hz[i])")
        }
    }

    /// Tilt is a straight line on a log axis, within the spec's published error.
    func testTiltIsStraight() {
        for (rate, limit) in [(44100.0, 0.074), (48000, 0.064), (96000, 0.057)] {
            let deviation = stride(from: 0.0, through: 1, by: 0.002).map { x -> Double in
                db(20 * pow(1000, x), tilt: 6, rate: rate) - (-12 + 12 * x)
            }
            let mean = (deviation.max()! + deviation.min()!) / 2
            XCTAssertLessThan(deviation.map { abs($0 - mean) }.max()!, limit + 0.03, "\(rate)")
        }
    }

    func testNothingRisesAboveZero() {
        let settings: [Float] = [-12, -5, 0, 5, 12]
        for rate in [44100.0, 48000, 88200, 96000] {
            for b in settings { for t in settings { for tilt in settings {
                let r = ToneResponse(bassDB: b, trebleDB: t, tiltDB: tilt, sampleRate: rate)
                for i in 0...60 {
                    XCTAssertLessThanOrEqual(r.db(at: 20 * pow(1000, Double(i) / 60)), 0.05, "\(b) \(t) \(tilt) \(rate)")
                }
            } } }
        }
    }

    func testNothingRisesAboveZeroInTheQuadModes() {
        for mode in [ToneMode.quad33, .quad34] { for rate in [44100.0, 48000, 96000] {
            for a in stride(from: Float(-12), through: 12, by: 1.5) { for b in stride(from: Float(-12), through: 12, by: 1.5) {
                let r = ToneResponse(mode: mode, bassDB: a, trebleDB: b, tiltDB: b / 4, sampleRate: rate)
                for i in 0...60 {
                    XCTAssertLessThanOrEqual(r.db(at: 20 * pow(1000, Double(i) / 60)), 0.05, "\(mode) \(a) \(b) \(rate)")
                }
            } }
        } }
    }

    /// A mode ignores the knob it lacks, and stops at the ends of its own ranges.
    func testModeRanges() {
        func curve(_ mode: ToneMode, _ bass: Float, _ treble: Float, _ tilt: Float) -> [Double] {
            let r = ToneResponse(mode: mode, bassDB: bass, trebleDB: treble, tiltDB: tilt, sampleRate: 48000)
            return [20, 300, 5000, 20000].map { r.db(at: $0) }
        }
        XCTAssertEqual(curve(.quad33, 4, -3, 9), curve(.quad33, 4, -3, 0))
        XCTAssertEqual(curve(.quad34, 3, 7, -2), curve(.quad34, 3, 0, -2))
        XCTAssertEqual(curve(.quad34, 12, 0, -12), curve(.quad34, 9, 0, -3))
        for mode in ToneMode.allCases {
            for db in curve(mode, 0, 0, 0) { XCTAssertEqual(db, 0, accuracy: 1e-9) }
        }
    }

    func testTiltUpIsBrighter() {
        for mode in [ToneMode.standard, .quad34] { for tilt in [Float(-3), 3] {
            let r = ToneResponse(mode: mode, bassDB: 0, trebleDB: 0, tiltDB: tilt, sampleRate: 48000)
            XCTAssertGreaterThan((r.db(at: 10000) - r.db(at: 50)) * Double(tilt), 0, "\(mode) \(tilt)")
        } }
    }

    func testBassPositions() {
        XCTAssertEqual(ToneMode.bassPositions.map { ToneMode.bassPosition($0.value) }, [0, 1, 2, 3, 4, 5, 6])
        XCTAssertEqual(ToneMode.bassName(-9), "Step 300 Hz")
        XCTAssertEqual(ToneMode.bassName(12), "Lift +9 dB", "past the end plays the end")
        XCTAssertNil(ToneMode.bassPosition(5))
        XCTAssertEqual(ToneMode.bassName(5), "Lift +3 dB to Lift +6 dB")
    }

    func testFlatAndLevel() {
        for hz in [20.0, 1000, 20000] { XCTAssertEqual(db(hz), 0, accuracy: 1e-9) }
        func level(_ bass: Float, _ treble: Float, _ tilt: Float) -> Double {
            ToneResponse(bassDB: bass, trebleDB: treble, tiltDB: tilt, sampleRate: 0).levelDB
        }
        XCTAssertEqual(level(12, 0, -12), -23.336, accuracy: 0.005)   // Bass and Tilt add up, from the firmware
        XCTAssertEqual(level(-6, 0, 0), 0, accuracy: 0.01)
        XCTAssertEqual(level(-6, -6, 0), 0, accuracy: 0.01)       // loudest in the middle
    }

    // MARK: Wire

    private func image() -> Data {
        var d = Data(count: Int(BULK_PARAMS_SIZE))
        d[0] = UInt8(WIRE_FORMAT_VERSION)
        d[1] = 1
        d[2] = 16
        d[3] = 8
        d[4] = 8
        d[BULK_TONE_OFFSET] = 1
        d[BULK_TONE_OFFSET + 1] = 2
        d[BULK_TONE_OFFSET + 2] = 0x34
        d[BULK_TONE_OFFSET + 3] = 0x12
        for (at, value) in [(4, Float(3.5)), (8, -2), (12, 6)] {
            withUnsafeBytes(of: value.bitPattern.littleEndian) {
                d.replaceSubrange(BULK_TONE_OFFSET + at..<BULK_TONE_OFFSET + at + 4, with: $0)
            }
        }
        return d
    }

    func testBulkSection() {
        let vm = DSPViewModel(transport: PwmWireTests.BulkTransport(bulk: image()))
        vm.toneEnabled = false
        XCTAssertTrue(vm.fetchAllParams(markDisconnectedOnFailure: false))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(vm.toneEnabled)
        XCTAssertEqual(vm.tone.mode, .quad34)
        XCTAssertEqual(vm.tone.outputMask, 0x1234)
        XCTAssertEqual([vm.tone.bassDB, vm.tone.trebleDB, vm.tone.tiltDB], [3.5, -2, 6])
        XCTAssertTrue(vm.firmwareSupportsTone)
        vm.firmwareWireFormatVersion = 39
        XCTAssertFalse(vm.firmwareSupportsTone)
    }

    /// A knob or automation on the device moves tone: the app reads the section again.
    func testDeviceSideChangeIsFollowed() {
        let vm = DSPViewModel(transport: PwmWireTests.BulkTransport(bulk: image()))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        vm.isDeviceConnected = true
        vm.applyNotifiedParamChange(offset: UInt16(BULK_TONE_OFFSET + 12), size: 4, payload: Data(count: 4))
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(vm.tone.tiltDB, 6)
    }

    func testWritesClampAndEncode() {
        let transport = LinksFakeTransport()
        let vm = DSPViewModel(transport: transport)
        vm.setTone(false)
        vm.setToneMode(.quad34)
        vm.setToneBass(20)
        vm.setToneTreble(-1.5)
        vm.setToneTilt(-20)
        vm.setToneMask(0x0102)
        vm.setToneOutputChannel(0, enabled: true)
        vm.setToneOutputChannel(8, enabled: false)
        func f32(_ v: Float) -> Data { withUnsafeBytes(of: v.bitPattern.littleEndian) { Data($0) } }
        let sent = transport.sent.filter { (VC.DYN.TONE_ENABLE.id...VC.DYN.TONE_MODE.id).contains($0.command.id) }
        XCTAssertEqual(sent, [
            .init(command: VC.DYN.TONE_ENABLE, value: 0, data: Data([0])),
            .init(command: VC.DYN.TONE_MODE, value: 0, data: Data([2])),
            .init(command: VC.DYN.TONE_BASS, value: 0, data: f32(12)),
            .init(command: VC.DYN.TONE_TREBLE, value: 0, data: f32(-1.5)),
            .init(command: VC.DYN.TONE_TILT, value: 0, data: f32(-12)),
            .init(command: VC.DYN.TONE_MASK, value: 0, data: Data([0x02, 0x01])),
            .init(command: VC.DYN.TONE_MASK, value: 0, data: Data([0x03, 0x01])),
            .init(command: VC.DYN.TONE_MASK, value: 0, data: Data([0x03, 0x00])),
        ])
        XCTAssertEqual(vm.tone.bassDB, 12)
    }

    /// Skips without a board.  Every value is put back.
    func testLiveRoundTrip() throws {
        let usb = try HardwareTest.requireDevice()
        let vm = AppState.shared.viewModel
        let floats: [(VendorCommand, (Float) -> Void)] = [
            (VC.DYN.TONE_BASS, vm.setToneBass), (VC.DYN.TONE_TREBLE, vm.setToneTreble), (VC.DYN.TONE_TILT, vm.setToneTilt),
        ]
        for (command, set) in floats {
            let original = try XCTUnwrap(HardwareTest.readFloat(usb, command))
            defer { set(original); XCTAssertEqual(HardwareTest.readFloat(usb, command), original) }
            for (value, want) in [(Float(-2.5), Float(-2.5)), (15, 12)] {
                set(value)
                XCTAssertEqual(HardwareTest.readFloat(usb, command), want)
            }
        }
        func bytes(_ command: VendorCommand, _ length: UInt16) -> [UInt8]? {
            HardwareTest.settle()
            return usb.getData(command, length: length).map { [UInt8]($0) }
        }
        // Read from the board: the app's first bulk load may not have landed yet.
        let maskBytes = try XCTUnwrap(bytes(VC.DYN.TONE_MASK, 2)), enabled = try XCTUnwrap(bytes(VC.DYN.TONE_ENABLE, 1)) == [1]
        let mode = try bytes(VC.DYN.TONE_MODE, 1).map { try XCTUnwrap(ToneMode(rawValue: Int($0[0]))) }
        let mask = UInt16(maskBytes[0]) | UInt16(maskBytes[1]) << 8
        defer { vm.setToneMask(mask); vm.setTone(enabled); if let mode { vm.setToneMode(mode) } }
        XCTAssertEqual(vm.firmwareSupportsToneModes, mode != nil)
        if mode != nil {
            vm.setToneMode(.quad33)
            XCTAssertEqual(bytes(VC.DYN.TONE_MODE, 1), [1])
        }
        vm.setToneMask(0x0003)
        XCTAssertEqual(bytes(VC.DYN.TONE_MASK, 2), [3, 0])
        vm.setTone(!enabled)
        XCTAssertEqual(bytes(VC.DYN.TONE_ENABLE, 1), [enabled ? 0 : 1])
        let image = try XCTUnwrap(bytes(VC.STORE.ALL_PARAMS, BULK_PARAMS_SIZE))
        XCTAssertEqual(Array(image[BULK_TONE_OFFSET..<BULK_TONE_OFFSET + 4]), [enabled ? 0 : 1, mode == nil ? 0 : 1, 3, 0])
    }

    // MARK: Presets

    func testCaptureCarriesTone() throws {
        let vm = DSPViewModel(transport: LinksFakeTransport())
        vm.toneEnabled = false
        vm.tone.mode = .quad33
        vm.tone.bassDB = 4
        vm.tone.tiltDB = -3
        vm.tone.outputMask = 0x000C
        let block = try XCTUnwrap(PresetDocument.capture(from: vm).tone)
        XCTAssertFalse(block.enabled)
        XCTAssertEqual([block.bassDb, block.trebleDb, block.tiltDb], [4, 0, -3])
        XCTAssertEqual(block.outputMask, 0x000C)
        XCTAssertEqual(block.mode, 1)
    }

    func testEditsMakeThePresetUnsaved() {
        let vm = DSPViewModel(transport: LinksFakeTransport())
        let saved = vm.captureSnapshot()
        func diff() -> [PresetDiff.Change] {
            PresetSnapshot.diff(from: saved, to: vm.captureSnapshot(), channelNames: vm.channelNames).changes
        }
        XCTAssertTrue(diff().isEmpty)
        vm.setToneBass(3)
        vm.setToneTilt(-1.5)
        vm.setTone(false)
        vm.setToneMask(0x0003)
        let changes = diff()
        XCTAssertEqual(Set(changes.map(\.category)), ["Tone"])
        XCTAssertEqual(changes.map(\.description), ["Tone: disabled", "Tone outputs: 0xFFFF → 0x0003",
                                                    "Tone bass: 0.0 dB → 3.0 dB", "Tone tilt: 0.0 dB → -1.5 dB"])
        vm.setToneMode(.quad34)
        XCTAssertTrue(diff().map(\.description).contains("Tone mode: Standard → Quad 34"))
    }

    func testQuad34BassReadsAsItsPosition() {
        let vm = DSPViewModel(transport: LinksFakeTransport())
        vm.setToneMode(.quad34)
        let saved = vm.captureSnapshot()
        vm.setToneBass(-6)
        XCTAssertEqual(PresetSnapshot.diff(from: saved, to: vm.captureSnapshot(), channelNames: vm.channelNames)
            .changes.map(\.description), ["Tone bass: Off → Step 170 Hz"])
    }

    // MARK: Control surfaces

    static var v30Radio: [CsNounDesc] {
        let continuous = CS_ACT_BIT(CS_ACT_ADJUST) | CS_ACT_BIT(CS_ACT_STEP) | CS_ACT_BIT(CS_ACT_INC)
            | CS_ACT_BIT(CS_ACT_DEC) | CS_ACT_BIT(CS_ACT_SET) | ControlSurfaceCatalogTests.contRO
        let gain = CsNounDesc(kind: CS_KIND_CONTINUOUS, actions: continuous, minQ8: -12 * 256, maxQ8: 12 * 256, unit: CS_UNIT_DB)
        let list = CS_ACT_BIT(CS_ACT_STEP) | CS_ACT_BIT(CS_ACT_INC) | CS_ACT_BIT(CS_ACT_DEC) | CS_ACT_BIT(CS_ACT_SET)
            | CS_ACT_BIT(CS_ACT_IND_EQUALS)
        return AutomationsTests.v28Radio
            + [CsNounDesc(kind: CS_KIND_BOOL, actions: ControlSurfaceCatalogTests.storedBool), gain, gain, gain,
               CsNounDesc(kind: CS_KIND_ENUM, enumCount: 3, actions: list)]
    }

    func testNouns() {
        let nouns = Array(CS_NOUN_TONE...CS_NOUN_TONE_MODE)
        let d = Self.v30Radio
        XCTAssertEqual(nouns, [111, 112, 113, 114, 115])
        XCTAssertEqual(d.count, 116)
        XCTAssertEqual(nouns.map { CsCatalog.nounName($0, indicator: false) }, ["Tone", "Tone Bass", "Tone Treble", "Tone Tilt", "Tone Mode"])
        XCTAssertEqual(nouns.map(CsPageLabel.nounLabel), ["Tone", "Bass", "Treble", "Tilt", "Tone Mode"])
        for n in nouns {
            XCTAssertEqual(CsCatalog.categories.filter { $0.nouns.contains(n) }.map(\.name), ["Tone"], "noun \(n)")
        }
        XCTAssertTrue(CsCatalog.displayPageNouns(d).contains(CS_NOUN_TONE_TILT))
        XCTAssertTrue(CsCatalog.barAllowed(CS_NOUN_TONE_BASS, d, barSupported: true))
        let macro = CS_MACRO_STEP_ACTIONS.reduce(UInt16(0)) { $0 | CS_ACT_BIT($1) }
        for offered in [CsCatalog.bindableNouns(d, actions: macro), CsCatalog.automationNouns(d),
                        CsCatalog.bindableNouns(d, actions: CS_ACT_BIT(CS_ACT_TOGGLE) | CS_ACT_BIT(CS_ACT_STEP))] {
            XCTAssertTrue(Set(offered).isSuperset(of: nouns))
        }
    }
}

/// Real mouse events through a Bass row: one click moves it, a double-click returns it to 0.
@MainActor
final class ToneSliderTests: XCTestCase {
    private var window: NSWindow!

    private func post(_ type: NSEvent.EventType, _ x: CGFloat, clicks: Int) throws {
        NSApp.postEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: x, y: 20), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks,
            pressure: type == .leftMouseUp ? 0 : 1)), atStart: false)
    }

    private func deliver() {
        while let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.1), inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
        }
    }

    func testDoubleClickResets() throws {
        let transport = LinksFakeTransport()
        let vm = DSPViewModel(transport: transport)
        let row = ParameterRow(title: "Bass", unit: "dB", value: 0, range: TONE_RANGE_DB, maxDecimals: 1,
                               resetValue: 0, set: { vm.setToneBass($0) })
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 50), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: row.frame(width: 300, height: 50, alignment: .bottom).padding(.bottom, 12))
        window.orderFront(nil)
        defer { window.close() }
        deliver()

        for clicks in [1, 2] {
            try post(.leftMouseDown, 230, clicks: clicks)
            try post(.leftMouseUp, 230, clicks: clicks)
            deliver()
            if clicks == 1 { XCTAssertGreaterThan(vm.tone.bassDB, 3, "one click moves the slider") }
        }
        XCTAssertEqual(vm.tone.bassDB, 0)
        XCTAssertEqual(transport.sent.last?.data, Data(count: 4))
    }
}

/// The tone window beside Loudness, dark, for review by eye.
@MainActor
final class ToneSnapshotTests: XCTestCase {
    private func makeVM() -> DSPViewModel {
        let vm = DSPViewModel(transport: LinksFakeTransport())
        vm.firmwareWireFormatVersion = WIRE_FORMAT_VERSION
        vm.isDeviceConnected = true
        vm.loudnessTrebleSupported = true
        vm.loudnessEnabled = true
        return vm
    }

    private func write(_ vm: DSPViewModel, _ name: String, size: CGSize = CGSize(width: 780, height: 600)) {
        DarkSnapshot.write(ToneView(vm: vm, tone: vm.tone), name: name, size: size)
    }

    func testWindow() {
        let vm = makeVM()
        write(vm, "tone-flat")
        vm.tone.tiltDB = 6
        write(vm, "tone-tilt")
        write(vm, "tone-min", size: CGSize(width: 740, height: 596))
        vm.tone.bassDB = 12
        vm.tone.trebleDB = -12
        vm.tone.tiltDB = -12
        vm.tone.outputMask = 0x0003
        write(vm, "tone-extreme")
        vm.toneEnabled = false
        write(vm, "tone-off")
        vm.toneEnabled = true
        vm.tone.mode = .quad33
        write(vm, "tone-quad33")
        vm.tone.mode = .quad34
        vm.tone.bassDB = 3
        vm.tone.tiltDB = -1
        write(vm, "tone-quad34")
        vm.tone.bassDB = 5
        write(vm, "tone-quad34-between")
        vm.firmwareWireFormatVersion = 39
        write(vm, "tone-unsupported")
        DarkSnapshot.write(LoudnessView(vm: vm, loudness: vm.loudness), name: "tone-ref-loudness", size: CGSize(width: 780, height: 470))
    }
}
