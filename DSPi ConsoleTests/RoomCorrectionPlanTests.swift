import XCTest
@testable import DSPi_Console

/// Covers the step between the setup screen and the device: what the user
/// picked becoming the sweeps that actually run.
///
/// The crossover is the reason this needs its own tests. It is the only choice
/// in the window that can destroy hardware, so which ones come off for the
/// sweeps, and which never do, has to be exactly what the screen says.
@MainActor
final class RoomCorrectionPlanTests: XCTestCase {

    /// One view model and one catalog for the whole class, on an unconnected
    /// USB object.  A live one receives connect callbacks and issues a full
    /// parameter fetch on the same serial queue the device tests use.
    private static let shared: (usb: USBDevice, catalog: AudioDeviceCatalog) = {
        (USBDevice(startMonitoring: false),
         AudioDeviceCatalog(startListening: false))
    }()

    /// A bass-managed stereo pair: each input to its own output and to the sub.
    private func makeModel() -> RoomCorrectionModel {
        let vm = DSPViewModel(transport: Self.shared.usb)
        vm.matrixRouting = Array(repeating: Array(repeating: false, count: 8),
                                 count: MAX_MATRIX_INPUTS)
        vm.matrixGain = Array(repeating: Array(repeating: Float(0), count: 8),
                              count: MAX_MATRIX_INPUTS)
        vm.matrixInvert = Array(repeating: Array(repeating: false, count: 8),
                                count: MAX_MATRIX_INPUTS)
        for input in 0..<2 {
            vm.matrixRouting[input][input] = true
            vm.matrixRouting[input][7] = true
        }
        vm.outputEnabled = Array(repeating: true, count: 8)
        return RoomCorrectionModel(vm: vm, catalog: Self.shared.catalog)
    }

    private func putCrossover(_ type: FilterType, _ hz: Float,
                              onOutput output: Int, of model: RoomCorrectionModel) {
        var band = FilterParams()
        band.type = type
        band.freq = hz
        let channel = model.vm.eqChannel(forOutput: output)
        if model.vm.xoverData[channel] == nil {
            model.vm.xoverData[channel] = Array(repeating: FilterParams(), count: 4)
        }
        model.vm.xoverData[channel]?[0] = band
    }

    // MARK: - What has been applied

    /// Two speakers, the second `quieter` dB down, measured and calculated.
    private func makeCalculated(quieter: Double = 0) -> RoomCorrectionModel {
        let model = makeModel()
        model.mode = .outputChannels
        model.modeChanged()
        model.selectedTargets = [0, 1]
        model.run.session.stubPositions((0..<3).map { index in
            .init(name: "P\(index)", measurements: [0, 1].map { speaker in
                .init(speakerIndex: speaker,
                      magnitudesDb: model.run.session.grid.frequencies.map {
                          75 - Double(speaker) * quieter + 6 * exp(-pow(log2($0 / 60) * 6, 2))
                      },
                      quality: CaptureQuality(), verdict: .pass, latencySeconds: 0.01)
            }, weight: 1)
        })
        model.captureGainBaselineIfNeeded()
        model.calculate()
        return model
    }

    /// The same, written to a DSPi that is still connected.
    private func makeApplied() async -> RoomCorrectionModel {
        let model = makeCalculated(quieter: 4)
        // The view model clears this once, on its first turn of the run loop.
        try? await Task.sleep(nanoseconds: 100_000_000)
        model.vm.selectedDevice = DSPiDevice(serial: "TESTDEVICE000000",
                                             locationID: 0x1D10_0000)
        await model.applyRun.stub(written: model.applyRun.plans(model), results: [], target: model.vm)
        return model
    }

    func testTheCorrectionIsOnlyOnTheDSPiWhileTheDSPiHoldsIt() async throws {
        let model = await makeApplied()
        let run = model.applyRun
        XCTAssertEqual(run.standing(model), .current)

        // As reloading the preset does, without this window being involved.
        let channel = try XCTUnwrap(run.written.first).destinationChannel
        let bands = model.vm.channelData[channel]
        model.vm.channelData[channel] = Array(repeating: FilterParams(), count: 10)
        XCTAssertEqual(run.standing(model), .replaced)
        model.vm.channelData[channel] = bands
        XCTAssertEqual(run.standing(model), .current)

        model.vm.outputGainDB[0] += 1
        XCTAssertEqual(run.standing(model), .replaced)
        model.vm.outputGainDB[0] -= 1

        let device = model.vm.selectedDevice
        model.vm.selectedDevice = nil
        XCTAssertEqual(run.standing(model), .disconnected)
        model.vm.selectedDevice = DSPiDevice(serial: "ANOTHERDEVICE000",
                                             locationID: 0x1D20_0000)
        XCTAssertEqual(run.standing(model), .disconnected)
        model.vm.selectedDevice = device
        XCTAssertEqual(run.standing(model), .current)
    }

    func testCalculatingAgainKeepsHoldOfWhatIsOnTheDSPi() async {
        let model = await makeApplied()
        model.calculate()
        XCTAssertEqual(model.applyRun.standing(model), .current, "nothing came out different")
        XCTAssertNotNil(model.applyRun.comparison, "it can still be bypassed")

        model.design.target.bassGainDb += 3
        model.calculate()
        XCTAssertEqual(model.applyRun.standing(model), .outOfDate)
        XCTAssertNotNil(model.applyRun.comparison)
    }

    func testTheTargetIsDrawnInOnePlaceOnEveryStep() throws {
        let model = makeCalculated(quieter: 4)
        for channel in [0, 1] {
            // As the Target step lays it over the measured average.
            let preset = model.design.presetCurve
            let level = RoomCorrectionModel.drawnLevel(try XCTUnwrap(model.average(channel)),
                                                       above: preset)
            let range = try XCTUnwrap(model.design.correctedRanges[channel])
            let drawn = model.design.drawnTarget(channel: channel)
            for (index, hz) in model.design.grid.frequencies.enumerated()
            where range.contains(hz) {
                XCTAssertEqual(drawn[index], preset[index] + level, accuracy: 0.3, "\(hz) Hz")
            }
        }
    }

    func testTheAppliedCorrectionStopsBeingCurrentWhenAnythingBehindItChanges() async {
        let model = makeCalculated(quieter: 4)
        XCTAssertEqual(model.applyRun.selected, [0, 1])
        XCTAssertFalse(model.applyRun.isApplied)

        await model.applyRun.stub(written: model.applyRun.plans(model), results: [], target: model.vm)
        XCTAssertTrue(model.applyRun.isCurrent(model))

        model.matchChannelLevels = false
        XCTAssertFalse(model.applyRun.isCurrent(model), "the levels differ from what was written")
        model.matchChannelLevels = true
        XCTAssertTrue(model.applyRun.isCurrent(model))

        model.design.target.bassGainDb += 3
        XCTAssertFalse(model.applyRun.isCurrent(model), "the target has moved")
        model.calculate()
        XCTAssertFalse(model.applyRun.isCurrent(model), "the filters differ from what was written")
        XCTAssertTrue(model.applyRun.isApplied, "the earlier correction is still on the device")
    }

    func testEveryGraphSharesOneZero() {
        let model = makeCalculated(quieter: 4)
        // The typical speaker sits on it, and a quieter one below.
        XCTAssertEqual(model.graphZeroDb, 75, accuracy: 1)
        XCTAssertEqual(RoomCorrectionModel.drawnLevel(model.average(1) ?? []),
                       model.graphZeroDb - 4, accuracy: 0.01)
    }

    func testAnEditedTargetIsToldFromItsPreset() {
        let design = CorrectionDesign()
        XCTAssertFalse(design.isEdited)
        design.target.tiltDbPerOctave -= 0.2
        XCTAssertTrue(design.isEdited)
        design.resetCurve()
        XCTAssertFalse(design.isEdited)
    }

    // MARK: - Disclosure surfacing

    func testInputModeNeverDisclosesACrossover() {
        // Input mode measures the system as configured, so a crossover is part
        // of what is being corrected rather than something in the way.
        let model = makeModel()
        model.mode = .outputChannels
        model.modeChanged()
        putCrossover(.lr4_hp, 80, onOutput: 0, of: model)
        XCTAssertFalse(model.crossoverDisclosures.isEmpty, "fixture check")

        model.mode = .inputChannels
        model.modeChanged()
        XCTAssertTrue(model.crossoverDisclosures.isEmpty)
    }

    func testOnlySelectedOutputsAreDisclosed() {
        let model = makeModel()
        model.mode = .outputChannels
        model.modeChanged()
        putCrossover(.lr4_hp, 80, onOutput: 0, of: model)
        putCrossover(.lr4_hp, 80, onOutput: 1, of: model)

        model.selectedTargets = [1]
        model.targetsChanged()

        XCTAssertEqual(model.crossoverDisclosures.map(\.outputIndex), [1])
    }

    // MARK: - Choices are not carried anywhere they were not made

    func testDeselectingATargetForgetsItsChoice() {
        let model = outputModel([0, 1])
        putCrossover(.lr4_hp, 80, onOutput: 0, of: model)
        model.keepCrossoverOutputs = [0]

        model.selectedTargets.remove(0)
        model.targetsChanged()

        XCTAssertTrue(model.keepCrossoverOutputs.isEmpty)
    }

    func testChangingModeForgetsEveryOutputChoice() {
        // An index names something else in the other mode.
        let model = outputModel([0, 1])
        model.keepCrossoverOutputs = [0, 1]
        model.driverOutputs = [1]
        model.setCrossover(.set(hz: 90))

        model.mode = .inputChannels
        model.modeChanged()

        XCTAssertTrue(model.keepCrossoverOutputs.isEmpty)
        XCTAssertTrue(model.driverOutputs.isEmpty)
        XCTAssertNil(model.crossoverChoice)
    }

    private func outputModel(_ outputs: Set<Int>) -> RoomCorrectionModel {
        let model = makeModel()
        model.mode = .outputChannels
        model.modeChanged()
        model.selectedTargets = outputs
        return model
    }

    // MARK: - The compensation baseline

    func testTheGainBaselineSurvivesTheDeviceBeingWritten() {
        // The reported bug: the plan took its baseline from the device's live
        // gain, which after one apply already carries a compensation. Applying
        // again added another, and the preamp climbed each time.
        let model = makeModel()
        model.vm.preampDB[0] = -6
        model.vm.outputGainDB[0] = -2

        model.captureGainBaselineIfNeeded()

        // An apply lands, so the live values now include the compensation.
        model.vm.preampDB[0] = -1.5
        model.vm.outputGainDB[0] = 2.5

        XCTAssertEqual(model.baselineInputPreamp(0), -6,
                       "the baseline is the state the room was measured in")
        XCTAssertEqual(model.baselineOutputGain(0), -2)
    }

    func testTheBaselineIsTakenOnceRatherThanRefreshed() {
        // Re-taking it later would capture a device that has already been
        // corrected, which is the same bug by a different route.
        let model = makeModel()
        model.vm.preampDB[0] = -6
        model.captureGainBaselineIfNeeded()

        model.vm.preampDB[0] = 3
        model.captureGainBaselineIfNeeded()

        XCTAssertEqual(model.baselineInputPreamp(0), -6)
    }

    func testWithoutAMeasurementTheLiveGainIsUsed() {
        // A project opened without measuring has no baseline of its own, and
        // the live value is the only honest answer available.
        let model = makeModel()
        model.vm.preampDB[0] = -4
        XCTAssertEqual(model.baselineInputPreamp(0), -4)
    }

    func testClearingTheBaselineLetsAFreshMeasurementTakeANewOne() {
        let model = makeModel()
        model.vm.preampDB[0] = -6
        model.captureGainBaselineIfNeeded()
        model.clearGainBaseline()

        model.vm.preampDB[0] = -1
        model.captureGainBaselineIfNeeded()
        XCTAssertEqual(model.baselineInputPreamp(0), -1)
    }

    // MARK: - The choice reaching the sweep

    func testCrossoversComeOffForTheSweepUnlessKept() throws {
        let model = outputModel([0, 1])
        putCrossover(.lr4_hp, 80, onOutput: 0, of: model)
        putCrossover(.lr4_hp, 80, onOutput: 1, of: model)
        model.keepCrossoverOutputs = [0]

        let plans = try model.speakerPlans()
        XCTAssertEqual(plans.map { $0.forcedPath?.bypassCrossoversOn }, [[], [1]])
    }

    func testACrossoverProtectingADriverNeverComesOff() throws {
        // By its corner, and by the user saying so however low the corner is.
        let model = outputModel([0, 1])
        putCrossover(.lr4_hp, 2000, onOutput: 0, of: model)
        putCrossover(.lr4_hp, 150, onOutput: 1, of: model)
        model.driverOutputs = [1]

        XCTAssertTrue(model.bypassedForMeasurement.isEmpty)
        XCTAssertTrue(try model.speakerPlans().allSatisfy {
            $0.forcedPath?.bypassCrossoversOn.isEmpty ?? false
        })
        XCTAssertTrue(model.unsafeSweeps.isEmpty)
    }

    func testADriverWithNoHighPassIsRefused() {
        let model = outputModel([0])
        model.driverOutputs = [0]
        XCTAssertEqual(model.unsafeSweeps.count, 1)
        XCTAssertFalse(model.run.canCapture(model: model))
    }

    func testTheSweepStaysOutOfWhatAHighPassWasSparing() throws {
        let model = outputModel([0, 7])
        model.targetRoles[7] = .subwoofer
        putCrossover(.lr4_hp, 100, onOutput: 0, of: model)
        putCrossover(.bw2_hp, 20, onOutput: 7, of: model)

        let plans = try model.speakerPlans()
        XCTAssertEqual(plans[0].sweep.startHz, 50, accuracy: 0.01)
        XCTAssertEqual(plans[1].sweep.startHz, 20 / 1.41, accuracy: 0.01)
    }

    func testTheSweepPlaysAtTheLevelTheCheckFound() throws {
        // It used to play at the core's default whatever the level check said.
        let model = outputModel([0])
        model.levelCheck.stub([0: .init(setting: SweepSetting(levelDbfs: -31, seconds: 11),
                                        problem: nil)])
        let sweep = try XCTUnwrap(try model.speakerPlans().first?.sweep)
        XCTAssertEqual(sweep.peakLevelDbfs, -31, accuracy: 0.001)
        XCTAssertEqual(sweep.durationSeconds, 11)
        let peak = try sweep.render().reduce(Float(0)) { max($0, abs($1)) }
        XCTAssertEqual(20 * log10(Double(peak)), -31, accuracy: 0.2)
    }

    func testThePathsOwnGainIsTakenOffTheMeasurement() throws {
        let model = outputModel([0])
        model.vm.preampDB = [-6, -6]
        model.vm.outputGainDB[0] = -4
        putCrossover(.lr4_hp, 80, onOutput: 0, of: model)

        var plan = try XCTUnwrap(try model.speakerPlans().first)
        XCTAssertEqual(plan.compensationDb.first ?? 0, -10, accuracy: 0.001)

        model.keepCrossoverOutputs = [0]
        plan = try XCTUnwrap(try model.speakerPlans().first)
        let at80 = try XCTUnwrap(model.run.session.grid.frequencies.firstIndex { $0 >= 80 })
        XCTAssertEqual(plan.compensationDb[at80], -16, accuracy: 0.2,
                       "an LR4 is 6 dB down at its corner")
    }

    // MARK: - The crossover step

    func testTheCrossoverStepAppearsOnlyWhenThereIsOneToChoose() {
        let model = outputModel([0, 1])
        XCTAssertFalse(model.steps.contains(.crossover))
        model.selectedTargets = [0, 1, 7]
        model.targetRoles[7] = .subwoofer
        XCTAssertTrue(model.steps.contains(.crossover))
        model.mode = .inputChannels
        model.modeChanged()
        XCTAssertFalse(model.steps.contains(.crossover))
    }

    func testANewCrossoverReachesOnlyOutputsThatShareTheirBass() {
        // Output 2 gets no input the subwoofer also gets. Taking its bass off
        // would lose it.
        let model = outputModel([0, 1, 2, 7])
        model.vm.matrixRouting[2][2] = true
        model.targetRoles[7] = .subwoofer
        model.setCrossover(.set(hz: 90))

        XCTAssertEqual(model.crossoverOutputs, [0, 1, 7])
        XCTAssertEqual(CrossoverPlan.highPassHz(model.plannedCrossoverBank(0)), 90)
        XCTAssertEqual(CrossoverPlan.lowPassHz(model.plannedCrossoverBank(7)), 90)
        XCTAssertNil(CrossoverPlan.highPassHz(model.plannedCrossoverBank(2)))
    }

    func testAnLfeInputsExtraGainIsNotMatchedAway() {
        let model = outputModel([0, 1, 7])
        model.targetRoles[7] = .subwoofer
        model.vm.matrixRouting[3][7] = true
        model.vm.matrixGain[3][7] = 10
        XCTAssertEqual(model.playbackGain(7), 0, accuracy: 1e-6)
    }

    func testInputModePlansForceNothingAtAll() throws {
        let model = makeModel()
        model.mode = .inputChannels
        model.modeChanged()

        let plans = try model.speakerPlans()
        XCTAssertFalse(plans.isEmpty)
        XCTAssertTrue(plans.allSatisfy { $0.forcedPath == nil })
        XCTAssertEqual(plans.map(\.playbackChannel), plans.map(\.speakerIndex),
                       "an input is driven directly")
    }

    func testPlansCarryTheChosenSweepLengthAndRole() throws {
        let model = makeModel()
        model.mode = .inputChannels
        model.modeChanged()
        model.selectedTargets = [0, 1]
        model.sweepSeconds = 12
        model.targetRoles[1] = .subwoofer

        let plans = try model.speakerPlans()
        XCTAssertEqual(plans.map(\.role), [.fullRange, .subwoofer])
        for plan in plans {
            XCTAssertEqual(plan.sweep.durationSeconds, 12, accuracy: 1e-9)
        }
        // A subwoofer sweep must not start where a full-range one does.
        let sub = try XCTUnwrap(plans.first { $0.role == .subwoofer })
        let full = try XCTUnwrap(plans.first { $0.role == .fullRange })
        XCTAssertLessThan(sub.sweep.endHz, full.sweep.endHz,
                          "a sub is not swept to 20 kHz")
    }

    func testPlansAreOrderedAndCoverEverySelectedTarget() throws {
        let model = makeModel()
        model.mode = .inputChannels
        model.modeChanged()
        model.selectedTargets = [1, 0]

        let plans = try model.speakerPlans()
        XCTAssertEqual(plans.map(\.speakerIndex), [0, 1],
                       "stable order, so a run is reproducible")
    }
}
