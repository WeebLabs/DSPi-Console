import SwiftUI
import XCTest
@testable import DSPi_Console

/// Tone controls (wire V40, caps v29): the response against the figures in the
/// firmware's tone_control_spec.md, the wire bytes, and the state around them.
final class ToneTests: XCTestCase {

    private func db(_ hz: Double, bass: Float = 0, treble: Float = 0, tilt: Float = 0, rate: Double = 48000) -> Double {
        ToneResponse(bassDB: bass, trebleDB: treble, tiltDB: tilt, sampleRate: rate).db(at: hz)
    }

    // MARK: Response

    /// Spec 3.1's worked examples: the curve hangs from 0 dB at its loudest end.
    func testPublishedExamples() {
        for rate in [44100.0, 48000, 96000] {
            let cases: [(bass: Float, tilt: Float, want: [Double])] = [
                (0, 6, [-12, -6, 0]), (0, -12, [0, -12, -24]), (6, 0, [0, -5.5, -6]), (-6, 0, [-6, -0.5, 0]),
            ]
            for c in cases {
                for (hz, want) in zip([20.0, 630, 20000], c.want) {
                    XCTAssertEqual(db(hz, bass: c.bass, tilt: c.tilt, rate: rate), want, accuracy: 0.3,
                                   "bass \(c.bass) tilt \(c.tilt) at \(hz) Hz, \(rate)")
                }
            }
        }
    }

    /// Spec 3.2's table, +6 dB at 48 kHz relative to the untouched end.
    func testBassAndTrebleShapes() {
        let hz = [20.0, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000]
        let bass = [6.0, 4.4, 3.2, 2.1, 0.7, 0.2, 0.1, 0, 0, 0]
        let treble = [0, 0, 0, 0.1, 0.3, 0.9, 2.1, 3.6, 4.8, 5.9]
        for i in hz.indices {
            XCTAssertEqual(db(hz[i], bass: 6) + 6, bass[i], accuracy: 0.1, "bass at \(hz[i])")
            XCTAssertEqual(db(hz[i], treble: 6) + 6, treble[i], accuracy: 0.1, "treble at \(hz[i])")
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
                    XCTAssertLessThanOrEqual(r.db(at: 20 * pow(1000, Double(i) / 60)), 1e-9, "\(b) \(t) \(tilt) \(rate)")
                }
            } } }
        }
    }

    func testFlatAndLimit() {
        for hz in [20.0, 1000, 20000] { XCTAssertEqual(db(hz), 0, accuracy: 1e-9) }
        let both = ToneResponse(bassDB: 12, trebleDB: 0, tiltDB: -12, sampleRate: 48000)
        XCTAssertEqual(both.bassGainDB, ToneResponse.filterMaxDB)
        XCTAssertEqual(both.trebleGainDB, -12)
        XCTAssertEqual(both.levelDB, -14)
        XCTAssertEqual(ToneResponse(bassDB: -6, trebleDB: 0, tiltDB: 0, sampleRate: 0).levelDB, 0)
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
        XCTAssertEqual(BULK_TONE_OFFSET, 6208)
        XCTAssertEqual(BULK_TONE_OFFSET + WIRE_TONE_PARAMS_SIZE, Int(BULK_PARAMS_SIZE))
        let vm = DSPViewModel(transport: PwmWireTests.BulkTransport(bulk: image()))
        vm.toneEnabled = false
        XCTAssertTrue(vm.fetchAllParams(markDisconnectedOnFailure: false))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(vm.toneEnabled)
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
        vm.setToneBass(20)
        vm.setToneTreble(-1.5)
        vm.setToneTilt(-20)
        vm.setToneMask(0x0102)
        vm.setToneOutputChannel(0, enabled: true)
        vm.setToneOutputChannel(8, enabled: false)
        func f32(_ v: Float) -> Data { withUnsafeBytes(of: v.bitPattern.littleEndian) { Data($0) } }
        let sent = transport.sent.filter { (VC.DYN.TONE_ENABLE.id...VC.DYN.TONE_MASK.id).contains($0.command.id) }
        XCTAssertEqual(sent, [
            .init(command: VC.DYN.TONE_ENABLE, value: 0, data: Data([0])),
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
        let mask = UInt16(maskBytes[0]) | UInt16(maskBytes[1]) << 8
        defer { vm.setToneMask(mask); vm.setTone(enabled) }
        vm.setToneMask(0x0003)
        XCTAssertEqual(bytes(VC.DYN.TONE_MASK, 2), [3, 0])
        vm.setTone(!enabled)
        XCTAssertEqual(bytes(VC.DYN.TONE_ENABLE, 1), [enabled ? 0 : 1])
        let image = try XCTUnwrap(bytes(VC.STORE.ALL_PARAMS, BULK_PARAMS_SIZE))
        XCTAssertEqual(Array(image[BULK_TONE_OFFSET..<BULK_TONE_OFFSET + 4]), [enabled ? 0 : 1, 0, 3, 0])
    }

    // MARK: Presets

    func testCaptureCarriesTone() {
        let vm = DSPViewModel(transport: LinksFakeTransport())
        vm.toneEnabled = false
        vm.tone.bassDB = 4
        vm.tone.tiltDB = -3
        vm.tone.outputMask = 0x000C
        let block = PresetDocument.capture(from: vm).tone
        XCTAssertFalse(block.enabled)
        XCTAssertEqual([block.bassDb, block.trebleDb, block.tiltDb], [4, 0, -3])
        XCTAssertEqual(block.outputMask, 0x000C)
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
    }

    // MARK: Control surfaces

    static var v29Radio: [CsNounDesc] {
        let continuous = CS_ACT_BIT(CS_ACT_ADJUST) | CS_ACT_BIT(CS_ACT_STEP) | CS_ACT_BIT(CS_ACT_INC)
            | CS_ACT_BIT(CS_ACT_DEC) | CS_ACT_BIT(CS_ACT_SET) | ControlSurfaceCatalogTests.contRO
        let gain = CsNounDesc(kind: CS_KIND_CONTINUOUS, actions: continuous, minQ8: -12 * 256, maxQ8: 12 * 256, unit: CS_UNIT_DB)
        return AutomationsTests.v28Radio
            + [CsNounDesc(kind: CS_KIND_BOOL, actions: ControlSurfaceCatalogTests.storedBool), gain, gain, gain]
    }

    func testNouns() {
        let nouns = Array(CS_NOUN_TONE...CS_NOUN_TONE_TILT)
        let d = Self.v29Radio
        XCTAssertEqual(nouns, [111, 112, 113, 114])
        XCTAssertEqual(d.count, 115)
        XCTAssertEqual(nouns.map { CsCatalog.nounName($0, indicator: false) }, ["Tone", "Tone Bass", "Tone Treble", "Tone Tilt"])
        XCTAssertEqual(nouns.map(CsPageLabel.nounLabel), ["Tone", "Bass", "Treble", "Tilt"])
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

    private func write(_ vm: DSPViewModel, _ name: String, size: CGSize = CGSize(width: 780, height: 500)) {
        DarkSnapshot.write(ToneView(vm: vm, tone: vm.tone), name: name, size: size)
    }

    func testWindow() {
        let vm = makeVM()
        write(vm, "tone-flat")
        vm.tone.tiltDB = 6
        write(vm, "tone-tilt")
        write(vm, "tone-min", size: CGSize(width: 740, height: 496))
        vm.tone.bassDB = 12
        vm.tone.trebleDB = -12
        vm.tone.tiltDB = -12
        vm.tone.outputMask = 0x0003
        write(vm, "tone-extreme")
        vm.toneEnabled = false
        write(vm, "tone-off")
        vm.firmwareWireFormatVersion = 39
        write(vm, "tone-unsupported")
        DarkSnapshot.write(LoudnessView(vm: vm, loudness: vm.loudness), name: "tone-ref-loudness", size: CGSize(width: 780, height: 470))
    }
}
