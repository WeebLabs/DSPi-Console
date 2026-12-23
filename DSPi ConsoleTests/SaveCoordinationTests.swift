import XCTest
@testable import DSPi_Console

/// When the sound counts as unsaved (`DSPViewModel`), what the app makes of the
/// device's save state (`DeviceSaving`), and the Settings window's undo
/// (`SettingsHistory`).
final class SaveCoordinationTests: XCTestCase {

    // MARK: Helpers

    /// A `DSPViewModel` for isolated dirty-detection tests. Constructing one
    /// repoints the shared interrupt monitor's handler at the new instance, so
    /// we save and restore it to avoid disturbing the app's live view model.
    private func makeIsolatedVM() -> DSPViewModel {
        let savedHandler = AppState.shared.interruptMonitor.onParamChanged
        let vm = DSPViewModel(transport: AppState.shared.usb)
        AppState.shared.interruptMonitor.onParamChanged = savedHandler
        return vm
    }

    // MARK: 1. Unsaved changes: the device says whether, the app says what

    func testTheDeviceDecidesWhatIsUnsaved() {
        let vm = makeIsolatedVM()
        vm.updateSavedSnapshot()
        vm.channelData[0]?[0] = FilterParams(type: .peaking, freq: 1000, q: 1.0, gain: 6.0)
        XCTAssertFalse(vm.hasUnsavedChanges, "until the device reports it")

        vm.saving.apply(DeviceSaveState(flags: []))
        vm.saving.apply(DeviceSaveState(flags: [.soundChanged]))
        XCTAssertTrue(vm.hasUnsavedChanges)
        XCTAssertTrue(vm.computeDiff().changes.contains { $0.category.contains("EQ") }, "\(vm.computeDiff().changes)")
        XCTAssertFalse(vm.unsavedChanges.predateApp)

        vm.saving.apply(DeviceSaveState(flags: []))
        XCTAssertFalse(vm.hasUnsavedChanges)
        XCTAssertFalse(vm.computeDiff().hasChanges, "saved or loaded: what is live is the new baseline")
        vm.saving.clear()
        XCTAssertFalse(vm.hasUnsavedChanges)
    }

    func testAChangeRightAfterAnUnseenLoadStartsFromTheNewPreset() {
        let vm = makeIsolatedVM()
        vm.saving.apply(DeviceSaveState(flags: []))
        vm.updateSavedSnapshot()
        // A macro loads a preset and turns a knob before the block is read back.
        vm.savedSnapshotIsStale = true
        vm.saving.apply(DeviceSaveState(flags: [.soundChanged]))
        vm.channelData[0]?[0] = FilterParams(type: .peaking, freq: 1000, q: 1.0, gain: 6.0)
        vm.adoptFetchedSnapshot()
        XCTAssertFalse(vm.computeDiff().hasChanges, "the other preset's filters are not changes")
        XCTAssertTrue(vm.unsavedChanges.predateApp)
    }

    func testChangesFromBeforeTheAppConnectedAreSaidToBeUnlisted() {
        let vm = makeIsolatedVM()
        vm.saving.apply(DeviceSaveState(flags: [.soundChanged]))
        vm.updateSavedSnapshot()
        XCTAssertTrue(vm.hasUnsavedChanges)
        XCTAssertTrue(vm.unsavedChanges.predateApp)
        vm.saving.apply(DeviceSaveState(flags: []))
        vm.saving.apply(DeviceSaveState(flags: [.soundChanged]))
        XCTAssertFalse(vm.unsavedChanges.predateApp)
    }

    func testCrossoverAndNamesAreListed() {
        let vm = makeIsolatedVM()
        vm.channelNames = ["USB L", "USB R", "Out L", "Out R", "Sub"]
        vm.updateSavedSnapshot()
        vm.xoverData[vm.chOut1]?[0] = FilterParams(type: .lr4_lp, freq: 1200, q: 0.707, gain: 0)
        XCTAssertTrue(vm.computeDiff().changes.contains { $0.category.contains("Crossover") })
        vm.updateSavedSnapshot()
        vm.channelNames[2] = "Living Room Mains"
        XCTAssertTrue(vm.computeDiff().hasChanges)
    }

    /// Wiring, limiters and the master volume are device settings.
    func testDeviceSettingsAreNotListed() {
        let vm = makeIsolatedVM()
        vm.updateSavedSnapshot()
        vm.masterVolumeDB = -17
        vm.spdifRxPin = vm.spdifRxPin == 11 ? 12 : 11
        vm.limiter.outputs[0].enabled.toggle()
        XCTAssertFalse(vm.computeDiff().hasChanges, "\(vm.computeDiff().changes.map(\.category))")
    }

    func testUnsavedChangesInWords() {
        let one = PresetDiff(changes: [.init(category: "EQ", description: "Band 1 changed")])
        XCTAssertTrue(UnsavedChanges(diff: one).text.contains("Band 1 changed"))
        XCTAssertFalse(UnsavedChanges(diff: one).text.contains("before this app"))
        XCTAssertTrue(UnsavedChanges(diff: one, predateApp: true).text.contains("There are also changes"))
        XCTAssertTrue(UnsavedChanges(predateApp: true).text.contains("from before this app connected"))
        XCTAssertNil(UnsavedChanges().automaticText)
        XCTAssertEqual(UnsavedChanges(automatic: []).automaticText,
                       "An automation changed the sound. Saving keeps that in the preset too.")
        XCTAssertEqual(UnsavedChanges(automatic: ["tone"]).automaticText,
                       "An automation changed tone. Saving keeps that in the preset too.")
    }

    func testPresetUndoReply() {
        XCTAssertNil(PresetUndo(reply: Data([0, 3])))
        XCTAssertNil(PresetUndo(reply: Data([1])))
        XCTAssertNil(PresetUndo(reply: Data([2, 10])))
        XCTAssertEqual(PresetUndo(reply: Data([2, 9])), PresetUndo(kind: .clear, slot: 9))
        XCTAssertEqual(PresetUndo(kind: .save, slot: 0).title, "Undo Save of Preset 1…")
    }

    func testEraseIsGuarded() {
        XCTAssertEqual(EraseDevice.Parts([.presets, .wireless]).payload, Data([5, 0x53, 0x41, 0x52, 0x45]))
    }

    // MARK: 2. The device's save state

    private func status(_ flags: DeviceSaveState.Flags, _ seconds: UInt8 = 0) -> SaveStatus {
        SaveStatus(DeviceSaveState(flags: flags, seconds: seconds))
    }

    func testSaveStateDecodesReplyAndNotification() {
        var reply = Data(count: 16)
        reply[0] = 0x0A; reply[1] = 0x01; reply[2] = 4; reply[3] = 0xFF
        let want = DeviceSaveState(flags: [.devicePending, .waitsForSilence, .temporary], seconds: 0xFF, lastResult: 4)
        XCTAssertEqual(DeviceSaveState(reply: reply), want)
        XCTAssertNil(DeviceSaveState(reply: reply.prefix(15)))
        let event = Data([0x02, 0x18, 0, 9, 0x0A, 0x01, 0xFF, 4])
        XCTAssertEqual(DeviceSaveState(notification: event), want)
        XCTAssertNil(DeviceSaveState(notification: Data([0x02, 0x17, 0, 9, 0x0A, 0x01, 0xFF, 4])))
    }

    func testCountdownFollowsTheDevice() {
        let device = SavingFakeTransport(flags: [.devicePending])
        device.savesAt = Date().addingTimeInterval(3)
        let saving = DeviceSaving(transport: device)
        let done = expectation(description: "saved")
        var seen: [SaveStatus] = []
        let watch = saving.$state.compactMap { $0.map(SaveStatus.init) }.removeDuplicates().sink {
            seen.append($0)
            if $0 == .saved { done.fulfill() }
        }
        saving.apply(DeviceSaveState(flags: [.devicePending], seconds: 3))
        wait(for: [done], timeout: 6)
        watch.cancel()
        XCTAssertEqual(seen, [.saving(seconds: 3), .saving(seconds: 2), .saving(seconds: 1), .saved])
    }

    func testStatusShowsTheMostImportantThingFirst() {
        XCTAssertEqual(status([]), .saved)
        XCTAssertEqual(status([.soundChanged, .temporary]), .saved, "neither is a waiting device setting")
        XCTAssertEqual(status([.devicePending], 3), .saving(seconds: 3))
        XCTAssertEqual(status([.valuePending, .waitsForSilence], 0xFF), .atSilence(volumeOnly: true))
        XCTAssertEqual(status([.devicePending, .valuePending, .waitsForSilence], 0xFF), .atSilence(volumeOnly: false))
        XCTAssertEqual(status([.held, .devicePending], 3), .held)
        XCTAssertEqual(status([.writeFailed, .held, .devicePending]), .failed)
        XCTAssertFalse(SaveStatus.saved.canSaveNow)
        XCTAssertTrue(SaveStatus.atSilence(volumeOnly: true).canSaveNow)
    }

    func testSettingsRoundTripTheWire() {
        let policy = SavePolicy(atSilence: true, seconds: 12)
        XCTAssertEqual(policy.payload, Data([1, 12]))
        XCTAssertEqual(SavePolicy(reply: policy.payload), policy)
        XCTAssertEqual(SavePolicy(seconds: 300).payload, Data([0, 60]))
        let volume = StartupVolume(fixed: true, db: -12.5)
        XCTAssertEqual(volume.payload, Data([1, 0, 0, 0x48, 0xC1]))
        XCTAssertEqual(StartupVolume(reply: volume.payload), volume)
        XCTAssertNil(StartupVolume(reply: Data([1, 0])))
    }

    func testTemporaryChangesReadAsOneSentence() {
        let names = { "Out \($0 + 1)" }
        XCTAssertTrue(TemporaryChanges(reply: Data(count: 4))!.isEmpty)
        XCTAssertEqual(TemporaryChanges(reply: Data([0x02, 0, 0, 0]))!.subject(outputName: names), "Limiter of Out 2")
        XCTAssertEqual(TemporaryChanges(reply: Data([0xFF, 0, 1, 1]))!.subject(outputName: names),
                       "8 limiters and output latency")
        XCTAssertEqual(TemporaryChanges(reply: Data([0, 0, 2, 0]))!.subject(outputName: names), "LG Sound Sync")
        XCTAssertTrue(TemporaryChanges(reply: Data([0, 0, 4, 1]))!.byAutomation)
    }

    // MARK: 3. Undo

    func testQuickEditsAreOneUndoStepAndKindsStayApart() {
        let history = SettingsHistory.shared
        history.forget()
        defer { history.forget() }
        history.willEditDevice()
        history.willEditDevice()
        XCTAssertEqual(history.entries.count, 1, "a slider drag is one step")
        history.willEditWiring()
        XCTAssertEqual(history.entries.map(\.subject), ["device settings", "inputs, outputs and pins"])
    }

    /// An undo, a restore and the page's applies/learns share one device
    /// status channel (spec §3.2) and serialize on `csBusy`. It counts claims
    /// rather than latching a bool, so a page teardown can't clear a claim the
    /// other holds.
    func testCsBusyCountsClaimsSoOneOwnerCannotClearAnother() {
        let history = SettingsHistory.shared
        XCTAssertFalse(history.csBusy, "no operation in flight to start with")

        // Two owners claim the channel (e.g. a slot apply, then a learn).
        history.beginCsOperation()
        XCTAssertTrue(history.csBusy)
        history.beginCsOperation()
        XCTAssertTrue(history.csBusy)

        // One finishing must NOT free the channel the other still holds.
        history.endCsOperation()
        XCTAssertTrue(history.csBusy, "the second claim still holds the channel")
        history.endCsOperation()
        XCTAssertFalse(history.csBusy, "released once every claim is done")

        // Over-releasing (a stale completion after a device switch) floors at
        // zero instead of going negative, which would strand the next claim.
        history.endCsOperation()
        XCTAssertFalse(history.csBusy)
        history.beginCsOperation()
        XCTAssertTrue(history.csBusy, "a fresh claim still registers")
        history.endCsOperation()
        XCTAssertFalse(history.csBusy)
    }
}
