import XCTest
@testable import DSPi_Console

/// The preset flows against a real board: what the app shows after each must
/// be what the board holds.  Opt-in (TEST_RUNNER_DSPI_FLASH_SWEEP=1), needs
/// two empty preset slots, and leaves the board as it was.
final class PresetLiveTests: XCTestCase {

    private var vm: DSPViewModel { AppState.shared.viewModel }

    private func offMain<T>(_ body: @escaping () -> T) -> T {
        let e = expectation(description: "off main")
        var out: T?
        DispatchQueue.global().async { out = body(); e.fulfill() }
        wait(for: [e], timeout: 120)
        return out!
    }

    /// Spins the main run loop until the app shows what is asked for.
    private func eventually(_ what: String, timeout: TimeInterval = 5, line: UInt = #line, _ done: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !done(), Date() < end { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(done(), what, line: line)
    }

    private func u8(_ c: VendorCommand) -> UInt8? { vm.transport.getData(c, length: 1)?.first }

    func testSaveUndoClearAndOwnWiring() throws {
        guard ProcessInfo.processInfo.environment["DSPI_FLASH_SWEEP"] == "1" else {
            throw XCTSkip("Opt-in: run with TEST_RUNNER_DSPI_FLASH_SWEEP=1 (writes flash on the board).")
        }
        _ = try HardwareTest.requireDevice()
        let vm = self.vm
        eventually("first read", timeout: 15) { vm.saving.state != nil && vm.savedSnapshot != nil }
        let home = vm.activePresetSlot
        let empty = (0..<10).filter { !vm.isPresetOccupied($0) }
        guard empty.count >= 2, vm.isPresetOccupied(home), !vm.hasUnsavedChanges, !vm.presetRecall.contains(.wiring) else {
            throw XCTSkip("Needs two empty slots and a saved active preset without its own wiring")
        }
        let (a, b) = (empty[0], empty[1])
        let gain = vm.outputGainDB[0], mck = try XCTUnwrap(u8(VC.CLOCK.MCK_PIN))
        let otherMck: UInt8 = mck == 13 ? 21 : 13

        // Save, change, save over, undo: the undo is announced, not refetched.
        XCTAssertEqual(offMain { vm.savePreset(slot: a) }, PRESET_OK)
        vm.setOutputGain(output: 0, db: gain - 2)
        eventually("the device reports the change") { vm.hasUnsavedChanges }
        XCTAssertTrue(vm.computeDiff().hasChanges)
        XCTAssertEqual(offMain { vm.saveActivePreset(a) }, PRESET_OK)
        eventually("saved") { !vm.hasUnsavedChanges && vm.saving.presetUndo == PresetUndo(kind: .save, slot: a) }
        XCTAssertEqual(offMain { vm.undoPreset(PresetUndo(kind: .save, slot: a)) }, .done)
        eventually("the earlier version shows") { abs(vm.outputGainDB[0] - gain) < 0.01 && vm.saving.presetUndo == nil }
        XCTAssertFalse(vm.hasUnsavedChanges)

        // Its own wiring, on and off, right after a load.
        var recall = vm.presetRecall
        recall.insert(.wiring)
        vm.setPresetRecall(recall)
        eventually("own wiring in use") { vm.saving.state?.flags.contains(.presetWiring) == true && vm.hasUnsavedChanges }
        XCTAssertEqual(vm.transport.setAndWait(VC.CLOCK.MCK_PIN, data: Data([otherMck])), .ok)
        XCTAssertEqual(offMain { vm.savePreset(slot: a) }, PRESET_OK)
        XCTAssertEqual(offMain { vm.loadPreset(slot: home) }, PRESET_OK)
        eventually("the device's wiring shows") { vm.mckPin == mck && !vm.presetRecall.contains(.wiring) }
        XCTAssertEqual(offMain { vm.loadPreset(slot: a) }, PRESET_OK)
        eventually("the preset's wiring shows") { vm.mckPin == otherMck && vm.presetRecall.contains(.wiring) }
        XCTAssertFalse(vm.hasUnsavedChanges)
        vm.setPresetRecall(vm.presetRecall.subtracting(.wiring))
        eventually("switched off, the device's wiring shows by itself") { vm.mckPin == mck }
        XCTAssertEqual(offMain { vm.loadPreset(slot: a) }, PRESET_OK)
        eventually("own again") { vm.mckPin == otherMck && !vm.hasUnsavedChanges }

        // Back up everything, clear both, restore, and look at the result.
        XCTAssertEqual(offMain { vm.copyPreset(from: a, to: b) }, PRESET_OK)
        XCTAssertEqual(offMain { vm.loadPreset(slot: home) }, PRESET_OK)
        var made: DeviceBackup?
        let backedUp = expectation(description: "backup")
        DeviceBackupCapture.run(vm: vm, progress: { _, _ in }) {
            if case .success(let v) = $0 { made = v } else { XCTFail("\($0)") }
            backedUp.fulfill()
        }
        wait(for: [backedUp], timeout: 120)
        var backup = try XCTUnwrap(made)
        XCTAssertEqual(backup.wiring?.io.mckPin, mck, "the device's own wiring")
        XCTAssertEqual(backup.presets.first { $0.slot == a }?.document.io.mckPin, otherMck, "the preset's")
        for slot in [a, b] {
            XCTAssertEqual(offMain { vm.deletePreset(slot: slot) }, PRESET_OK)
            XCTAssertTrue(offMain { vm.waitForPresetDeletion(slot: slot) })
        }
        backup.presets.removeAll { ![a, b].contains($0.slot) }
        var outcome: DeviceRestoreReport?
        let restored = expectation(description: "restore")
        let engine = DeviceRestoreEngine(backup: backup, vm: vm) { _, _ in }
        engine.run { outcome = $0; restored.fulfill() }
        wait(for: [restored], timeout: 240)
        let report = try XCTUnwrap(outcome)
        XCTAssertNil(report.aborted)
        XCTAssertEqual(report.presetsRestored.count, 2, "\(report)")
        print("restore skipped: \(report.skipped)")
        for slot in [a, b] {
            XCTAssertEqual(offMain { vm.loadPreset(slot: slot) }, PRESET_OK)
            eventually("slot \(slot) has its own wiring back") { vm.mckPin == otherMck && vm.presetRecall.contains(.wiring) }
        }

        // Clearing the active preset: the app follows by itself.
        XCTAssertEqual(offMain { vm.deletePreset(slot: b) }, PRESET_OK)
        eventually("cleared: default sound on the device's wiring") {
            vm.mckPin == mck && !vm.presetRecall.contains(.wiring) && !vm.isPresetOccupied(b) && !vm.hasUnsavedChanges
        }
        XCTAssertEqual(offMain { vm.loadPreset(slot: home) }, PRESET_OK)
        XCTAssertEqual(offMain { vm.deletePreset(slot: a) }, PRESET_OK)
        eventually("as it began") { abs(vm.outputGainDB[0] - gain) < 0.01 && vm.mckPin == mck && !vm.isPresetOccupied(a) }
        XCTAssertEqual(vm.activePresetSlot, home)
    }
}
