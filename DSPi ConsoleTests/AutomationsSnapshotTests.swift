import SwiftUI
import XCTest
@testable import DSPi_Console

/// Renders the Automations page, dark, at the width of the Settings detail column.
/// The page reads the shared view model, so its state is put back afterwards.
@MainActor
final class AutomationsSnapshotTests: XCTestCase {

    private var restore: () -> Void = {}

    override func setUp() {
        let vm = AppState.shared.viewModel
        let old = (vm.csCaps, vm.csNounDescs, vm.csMacros, vm.csAutoTriggers, vm.csAutoStatus, vm.csExtStatus,
                   vm.isDeviceConnected, vm.presetNames)
        restore = {
            (vm.csCaps, vm.csNounDescs, vm.csMacros, vm.csAutoTriggers, vm.csAutoStatus, vm.csExtStatus,
             vm.isDeviceConnected, vm.presetNames) = old
        }
        var caps = ControlSurfaceCatalogTests.caps
        caps.capsVersion = CS_AUTOMATION_CAPS
        vm.csCaps = caps
        vm.csNounDescs = AutomationsTests.v28Radio
        vm.csMacros = Array(repeating: CsMacro(), count: CS_MAX_MACROS)
        vm.csAutoTriggers = Array(repeating: CsAutoTrigger(), count: CS_MAX_MACROS)
        vm.csAutoStatus = CsAutoStatusPacket()
        vm.isDeviceConnected = true
        vm.presetNames = ["Music", "Movies"] + Array(repeating: "", count: 8)
    }

    override func tearDown() { restore() }

    private func term(_ noun: Int, _ op: UInt8, _ value: Int, targets: UInt16 = 0, flags: UInt8 = 0) -> CsAutoTerm {
        CsAutoTerm(noun: UInt8(noun), op: op, flags: flags, targets: targets, value: Int16(value))
    }

    private func fill() {
        let vm = AppState.shared.viewModel
        var dts = CsMacro(name: "DTS Movie Night", stepCount: 2)
        dts.steps[0] = CsMacroStep(noun: UInt8(CS_NOUN_PRESET), action: UInt8(CS_ACT_SET), value: 1)
        dts.steps[1] = CsMacroStep(noun: UInt8(CS_NOUN_LOUDNESS), action: UInt8(CS_ACT_SET), value: 1, preDelay: 150)
        vm.csMacros[0] = dts
        vm.csAutoTriggers[0].add(.events, term(CS_NOUN_SPDIF_FORMAT, CS_AUTO_OP_EQ, 2))
        vm.csAutoTriggers[0].add(.conditions, term(CS_NOUN_INPUT_SOURCE, CS_AUTO_OP_EQ, 1))
        var quiet = CsMacro(name: "Amplifiers Off", stepCount: 1)
        quiet.steps[0] = CsMacroStep(noun: UInt8(CS_NOUN_USER_MUTE), action: UInt8(CS_ACT_SET), value: 1)
        vm.csMacros[1] = quiet
        vm.csAutoTriggers[1].add(.events, term(CS_NOUN_LEVEL, CS_AUTO_OP_LT, -45 * 256, targets: 0x0003, flags: CS_FLAG_REQUIRE_ALL))
        vm.csAutoTriggers[1].add(.events, term(CS_NOUN_BT_CONNECTED, CS_AUTO_OP_EQ, 0))
        vm.csMacros[2] = CsMacro(name: "Reading", stepCount: 1)
        vm.csMacros[2].steps[0] = quiet.steps[0]
        vm.csAutoStatus.trippedMask = 0b010
        vm.csAutoStatus.runCount[0] = 3
        vm.csAutoStatus.runCount[1] = 8
    }

    private func write(_ name: String, expanded: Set<Int> = [], height: CGFloat) {
        DarkSnapshot.write(ControlSurfacesSettingsTab(section: .macros, expandedMacros: expanded),
                           name: name, size: CGSize(width: 520, height: height), settle: 0.4)
    }

    func testEmpty() { write("automations-empty", height: 420) }

    func testCards() {
        fill()
        write("automations-cards", height: 620)
        AppState.shared.viewModel.csAutoStatus.state = 0
        write("automations-paused", height: 620)
    }

    func testEditor() {
        fill()
        write("automations-editor", expanded: [0], height: 1300)
        write("automations-editor-two-events", expanded: [1], height: 1300)
        write("automations-editor-manual", expanded: [2], height: 900)
    }

    /// Lines that must wrap, the "and" join, unused conditions, waits and a step with no channel.
    func testEditorLongLines() {
        let vm = AppState.shared.viewModel
        var m = CsMacro(name: "Everything", stepCount: 5)
        m.steps[0] = CsMacroStep(noun: UInt8(CS_NOUN_OUTPUT_GAIN), action: UInt8(CS_ACT_SET), targets: 0x00FF, value: -12 * 256, preDelay: 6000)
        m.steps[1] = CsMacroStep(noun: UInt8(CS_NOUN_FILTER_FREQ), action: UInt8(CS_ACT_INC), index: 3, targets: 0x0003)
        m.steps[2] = CsMacroStep(noun: UInt8(CS_NOUN_PRESET), action: UInt8(CS_ACT_INC), flags: CS_FLAG_WRAP)
        m.steps[3] = CsMacroStep(noun: UInt8(CS_NOUN_USER_MUTE), action: UInt8(CS_ACT_TOGGLE))
        m.steps[4] = CsMacroStep(noun: UInt8(CS_NOUN_OUTPUT_MUTE), action: UInt8(CS_ACT_SET), value: 1)
        vm.csMacros[0] = m
        vm.csAutoTriggers[0].add(.events, term(CS_NOUN_LEVEL, CS_AUTO_OP_LT, -45 * 256, targets: 0x0F0F))
        vm.csAutoTriggers[0].add(.events, term(CS_NOUN_BT_CONNECTED, CS_AUTO_OP_EQ, 1))
        vm.csAutoTriggers[0].add(.events, term(CS_NOUN_INPUT_SOURCE, CS_AUTO_OP_NE, 1))
        vm.csAutoTriggers[0].setFlag(CS_AUTO_FLAG_ALL_EVENTS, true)
        vm.csAutoTriggers[0].add(.conditions, term(CS_NOUN_USER_MUTE, CS_AUTO_OP_EQ, 0))
        vm.csAutoTriggers[0].add(.conditions, term(CS_NOUN_PRESET, CS_AUTO_OP_EQ, 1))
        write("automations-editor-long", expanded: [0], height: 2300)
    }

    /// Firmware before caps v28 has the steps alone.
    func testOlderFirmware() {
        fill()
        let vm = AppState.shared.viewModel
        vm.csCaps.capsVersion = CS_CHANNEL_MASK_CAPS
        vm.csAutoTriggers = Array(repeating: CsAutoTrigger(), count: CS_MAX_MACROS)
        write("automations-older-firmware", expanded: [0], height: 900)
    }
}
