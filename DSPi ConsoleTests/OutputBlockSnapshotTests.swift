import SwiftUI
import XCTest
@testable import DSPi_Console

/// Dark renders of Settings > Outputs in the states the main output switch and
/// count bring, and of the I2S input section it is laid out after.
@MainActor
final class OutputBlockSnapshotTests: XCTestCase {
    private var vm: DSPViewModel { AppState.shared.viewModel }

    /// An RP2350 or RP2040 whose pin map follows from the view model's own state.
    private func board(_ platform: String = "RP2350", on: Bool = true, count: Int = 4, pending: OutputBlock? = nil,
                       types: [UInt8] = [0, 0, 0, 0], pins: [UInt8] = [6, 7, 8, 9], right: [UInt8] = [7, 6, 9, 8],
                       adat: UInt8? = nil, i2sInput: Bool = false, rate: UInt32 = 48000) {
        let vm = self.vm
        vm.platformName = platform
        vm.firmwareWireFormatVersion = WIRE_FORMAT_VERSION
        vm.outputBlock = OutputBlock(on: on, count: count)
        vm.pendingOutputBlock = pending
        vm.outputSlotTypes = types
        vm.outputPins = pins
        vm.outputPinsR = right
        vm.pwmLevels = [PWM_LEVEL_HIGH, PWM_LEVEL_LOW, PWM_LEVEL_HIGH, PWM_LEVEL_HIGH]
        vm.adatSupported = platform == "RP2350"
        vm.adatEnabled = adat != nil
        vm.adatPin = adat ?? ADAT_PIN_DEFAULT
        vm.inputSourceSupported = true
        vm.i2sInputSupported = true
        vm.i2sInputEnabled = i2sInput
        vm.i2sInputChannels = platform == "RP2350" ? 4 : 2
        vm.i2sRxPins = I2S_RX_PIN_DEFAULTS
        vm.telemetry.sampleRateHz = rate

        var claims: [PinClaim] = []
        for s in 0..<vm.numOutputSlots {
            let pwm = types[s] == OUTPUT_TYPE_PWM
            let own: [UInt8] = pwm ? [pins[s], right[s]] : [pins[s]]
            for (role, pin) in own.enumerated() {
                claims.append(PinClaim(gpio: pin, functionID: (pwm ? PinFunction.pwmOut : .output).rawValue, index: UInt8(s),
                                       active: vm.outputBlock.uses(s), role: UInt8(role), csType: 0))
            }
        }
        if let adat { claims.append(PinClaim(gpio: adat, functionID: PinFunction.adatTx.rawValue, index: 0, active: true, role: 0, csType: 0)) }

        let valid: UInt64 = (0...22).reduce(0) { $0 | 1 << UInt64($1) } | 0x7 << 26
        func reply(_ pins: [UInt8], inUse: Bool, except me: (PinClaim) -> Bool) -> PinAvailability {
            let held = claims.filter { $0.active && !me($0) }.reduce(UInt64(0)) { $0 | 1 << UInt64($1.gpio) }
            var flags: PinAvailFlags = inUse ? [.inUse] : []
            if pins.allSatisfy({ held & 1 << UInt64($0) == 0 }) { flags.insert(.startOK) }
            return PinAvailability(status: 0, flags: flags, generation: 1, masks: [[PinMaskPair(valid: valid, free: valid & ~held)]])
        }
        var snap = PinMapSnapshot()
        snap.support = .supported
        snap.claims = claims
        for s in 0..<vm.numOutputSlots {
            let r = reply([pins[s]], inUse: vm.outputBlock.uses(s)) { $0.isOwned(by: .output, index: s) }
            snap.avail[.output(s)] = r
            snap.avail[.pwm(s)] = r
        }
        snap.avail[.adatTx] = reply([vm.adatPin], inUse: adat != nil) { $0.function == .adatTx }
        for p in 0..<4 { snap.avail[.i2sRx(p)] = reply([vm.i2sRxPins[p]], inUse: i2sInput) { _ in false } }
        vm.pinMap.injectForTesting(snap)
    }

    private var saved: (() -> Void)?

    override func setUp() async throws {
        let vm = self.vm
        let old = (vm.platformName, vm.firmwareWireFormatVersion, vm.outputBlock, vm.outputSlotTypes, vm.outputPins, vm.outputPinsR)
        let more = (vm.pwmLevels, vm.adatSupported, vm.adatEnabled, vm.adatPin, vm.inputSourceSupported, vm.i2sInputSupported)
        let inputs = (vm.i2sInputEnabled, vm.i2sInputChannels, vm.i2sRxPins, vm.telemetry.sampleRateHz, vm.pinMap.snapshot)
        saved = {
            (vm.platformName, vm.firmwareWireFormatVersion, vm.outputBlock, vm.outputSlotTypes, vm.outputPins, vm.outputPinsR) = old
            (vm.pwmLevels, vm.adatSupported, vm.adatEnabled, vm.adatPin, vm.inputSourceSupported, vm.i2sInputSupported) = more
            (vm.i2sInputEnabled, vm.i2sInputChannels, vm.i2sRxPins, vm.telemetry.sampleRateHz) = (inputs.0, inputs.1, inputs.2, inputs.3)
            vm.pinMap.injectForTesting(inputs.4)
            vm.pendingOutputBlock = nil
        }
    }

    override func tearDown() async throws { saved?() }

    private func shoot(_ name: String, failure: String? = nil, unused: Bool = false, height: CGFloat = 900) {
        DarkSnapshot.write(HardwareSettingsTab(section: .outputs, failure: failure, unusedShown: unused), name: "outputs_\(name)",
                           size: CGSize(width: 450, height: height))
    }

    func testRP2350() {
        board()
        shoot("rp2350_4")
        board(count: 2)
        shoot("rp2350_2")
        board(count: 2, types: [OUTPUT_TYPE_PWM, OUTPUT_TYPE_I2S, 0, 0], pins: [10, 7, 8, 9], right: [11, 6, 9, 8])
        shoot("rp2350_types", height: 1000)
        board(count: 2, types: [OUTPUT_TYPE_PWM, OUTPUT_TYPE_I2S, OUTPUT_TYPE_PWM, 0], pins: [10, 7, 18, 8],
              right: [11, 6, 19, 9], adat: 8)
        shoot("rp2350_unused_shown", unused: true, height: 1100)
        board(count: 2, adat: 8)
        shoot("rp2350_raise_blocked")
        board(on: false, count: 4, pending: OutputBlock(on: true, count: 4))
        shoot("rp2350_pending")
    }

    func testSwitchedOff() {
        board(on: false)
        shoot("off_adat_off")
        board(on: false, count: 2, adat: 12)
        shoot("off_adat_on")
        board(on: false, count: 2, adat: 12, rate: 96000)
        shoot("off_adat_on_96k")
    }

    func testRefusal() {
        board(on: false, count: 2, adat: 6)
        let target = OutputBlock(on: true, count: 2)
        shoot("refused", failure: DSPViewModel.outputRefusalMessage(PIN_CONFIG_PIN_IN_USE, target: target, enabling: true,
                                                                    problems: vm.outputStartProblems(for: target)), height: 940)
    }

    func testRP2040() {
        board("RP2040")
        vm.outputBlock = OutputBlock(on: true, count: 2)
        shoot("rp2040_2", height: 480)
        board("RP2040", count: 1)
        shoot("rp2040_1", height: 480)
    }

    /// Stats > Buffer Fill Levels: a slot not in use has no fill to show.
    func testStatsRows() {
        let rows = VStack(spacing: 6) {
            BufferFillRow(title: "Out 1/2 (no pin)", fillPct: 50, minPct: 44, maxPct: 58, thresholds: .spdif, color: .blue)
            BufferFillRow(title: "Out 3/4 (I2S)", fillPct: 0, minPct: 0, maxPct: 0, thresholds: .spdif, color: .orange, stopped: true)
        }.padding(12)
        DarkSnapshot.write(rows, name: "stats_buffer_rows", size: CGSize(width: 320, height: 110))
    }

    /// The section the outputs page follows, on the page it lives on.
    func testI2SInputReference() {
        board(i2sInput: true)
        DarkSnapshot.write(HardwareSettingsTab(section: .spdif), name: "inputs_i2s_reference",
                           size: CGSize(width: 450, height: 900))
        DarkSnapshot.write(HardwareSettingsTab(section: .spdif, unusedShown: true), name: "inputs_i2s_reference_unused",
                           size: CGSize(width: 450, height: 900))
    }
}
