import Accelerate
import CoreAudio
import XCTest
@testable import DSPi_Console

/// Runs the whole wizard against a simulated DSPi, amplifiers and room, and
/// checks how loud each channel really ends up.
///
/// The simulation plays every sweep through what the view model says the device
/// is doing at that moment - routing, gains, EQ, crossovers - so a gain counted
/// twice or a setting left behind shows up as a wrong level.
@MainActor
final class LevelMatchingWizardTests: XCTestCase {

    /// The device and the room, seen from the audio side.
    @MainActor
    private final class Room: AudioCaptureBackend {
        let vm: DSPViewModel
        /// What each connected output's amplifier and speaker do.
        var gainDb: [Int: Double] = [:]
        var speaker: [Int: [FilterParams]] = [:]
        /// What the room adds at each microphone position.
        var modes: [Int: [[FilterParams]]] = [:]
        var position = 0
        /// Rumble falling 12 dB an octave from 20 Hz, and what lies below that.
        var rumble = 0.0
        var infrasonic = 0.0
        /// The microphone, wrong in the bass and uncalibrated.
        var microphone: [FilterParams] = []

        var isRunning = false
        var sampleRate = 48000.0
        var overloadCount = 0
        private(set) var loudestPeak: Float = 0
        private(set) var heard: [Set<Int>] = []
        /// Whether a sweep lasts long enough for something to happen meanwhile.
        var takesTime = false
        /// Called while a sweep plays.
        var onPlay: (() -> Void)?
        private var recording: [Float] = []

        init(vm: DSPViewModel) { self.vm = vm }

        func start(device: AudioDeviceInfo, channelIndex: Int) throws { isRunning = true }
        func stop() -> [Float] { isRunning = false; return recording }
        func peakAndReset() -> Float { 0.1 }

        /// Leave the level check out of what the sweeps are judged by.
        func forget() {
            heard = []
            loudestPeak = 0
        }

        /// Everything between a program input and the air for one output.
        func chain(input: Int, output: Int) -> (db: Double, bands: [FilterParams])? {
            guard vm.matrixRouting[input][output], vm.outputEnabled[output],
                  let amplifier = gainDb[output] else { return nil }
            let channel = vm.eqChannel(forOutput: output)
            let gain = vm.preampDB[input] + vm.matrixGain[input][output]
                + vm.outputGainDB[output]
            return (Double(gain) + amplifier,
                    (vm.channelData[input] ?? []) + (vm.channelData[channel] ?? [])
                        + (vm.xoverData[channel] ?? []) + (speaker[output] ?? []))
        }

        func play(samples: [Float], channelIndex: Int) throws {
            loudestPeak = max(loudestPeak, samples.reduce(0) { max($0, abs($1)) })
            var air = [Double](repeating: 0, count: samples.count + 4800)
            var reached: Set<Int> = []
            for output in gainDb.keys {
                guard let chain = chain(input: channelIndex, output: output) else { continue }
                reached.insert(output)
                let gain = pow(10, chain.db / 20)
                var signal = samples.map { Double($0) * gain }
                    + [Double](repeating: 0, count: 4800)
                Self.filter(&signal, through: chain.bands
                    + (modes[output]?[position] ?? []) + microphone)
                for index in air.indices { air[index] += signal[index] }
            }
            heard.append(reached)
            onPlay?()
            var state: UInt64 = 88172645463325252
            state &+= UInt64(heard.count) &* 0x9E3779B97F4A7C15
            var low = 0.0, lower = 0.0, phase = 0.0
            recording = air.map {
                state ^= state << 13; state ^= state >> 7; state ^= state << 17
                let white = Double(Int64(bitPattern: state)) / Double(Int64.max)
                low += 0.00262 * (white - low)
                lower += 0.00262 * (low - lower)
                phase += 2 * .pi * 4 / 48000
                return Float($0 + white * 1e-5 + lower * 40 * rumble + sin(phase) * infrasonic)
            }
        }

        private static func filter(_ x: inout [Double], through bands: [FilterParams]) {
            let sections = bands.filter { $0.type != .flat && !$0.bypass }.flatMap {
                $0.type.isCrossover ? DSPMath.crossoverSections(p: $0)
                                    : [DSPMath.calculateCoefficients(p: $0)]
            }
            guard !sections.isEmpty,
                  let setup = vDSP_biquad_CreateSetupD(
                      sections.flatMap { [$0.b0, $0.b1, $0.b2, $0.a1, $0.a2] },
                      vDSP_Length(sections.count)) else { return }
            defer { vDSP_biquad_DestroySetupD(setup) }
            var delay = [Double](repeating: 0, count: 2 * sections.count + 2)
            var filtered = x
            vDSP_biquadD(setup, &delay, x, 1, &filtered, 1, vDSP_Length(x.count))
            x = filtered
        }

        /// The true level a listener gets, averaged over the positions, with
        /// nothing of the microphone in it.
        func level(input: Int, output: Int, band: ClosedRange<Double>,
                   crossover: Bool = true, relativeTo shape: (Double) -> Double) -> Double {
            guard let chain = chain(input: input, output: output) else { return -200 }
            let bands = chain.bands.filter { crossover || !$0.type.isCrossover
                || (speaker[output] ?? []).contains($0) }
            var power = 0.0, count = 0.0
            for mode in modes[output] ?? [[]] {
                for step in 0...200 {
                    let hz = band.lowerBound
                        * pow(band.upperBound / band.lowerBound, Double(step) / 200)
                    let db = chain.db - shape(hz)
                        + Double(DSPMath.responseAt(freq: Float(hz), filters: bands + mode))
                    power += pow(10, db / 10)
                    count += 1
                }
            }
            return 10 * log10(power / count)
        }
    }

    /// The playback half, since the two protocols disagree about `stop`.
    @MainActor
    private final class Speakers: AudioPlaybackBackend {
        let room: Room
        init(_ room: Room) { self.room = room }
        var isRunning = false
        var underrunCount = 0
        func play(samples: [Float], device: AudioDeviceInfo, channelIndex: Int,
                  completion: @escaping (Result<Void, Error>) -> Void) throws {
            finished = completion
            try room.play(samples: samples, channelIndex: channelIndex)
            guard room.takesTime else { return finish(.success(())) }
            Task {
                try? await Task.sleep(nanoseconds: 50_000_000)
                finish(.success(()))
            }
        }

        /// As the real one does: a stop is a failure, in Swift's own words.
        func stop() { finish(.failure(CancellationError())) }

        private var finished: ((Result<Void, Error>) -> Void)?
        private func finish(_ result: Result<Void, Error>) {
            let completion = finished
            finished = nil
            completion?(result)
        }
    }

    /// Reads back what the view model holds, standing in for the hardware.
    @MainActor
    final class Device: CorrectionApplyTarget {
        let vm: DSPViewModel
        init(_ vm: DSPViewModel) { self.vm = vm }
        var deviceSerial: String? { vm.deviceSerial }
        var routingSnapshot: [[Bool]] { vm.matrixRouting }
        var links: ChannelLinkTable { vm.links }
        func setLinks(_ links: ChannelLinkTable) async { await vm.setLinks(links) }
        func writeBand(channel: Int, band: Int, params: FilterParams) {
            vm.writeBand(channel: channel, band: band, params: params)
        }
        func readBand(channel: Int, band: Int) -> FilterParams? { vm.channelData[channel]?[band] }
        func writeOutputGain(output: Int, db: Float) async {
            await vm.writeOutputGain(output: output, db: db)
        }
        func readOutputGain(output: Int) -> Float? { vm.outputGainDB[output] }
        func writeInputPreamp(channel: Int, db: Float) async {
            await vm.writeInputPreamp(channel: channel, db: db)
        }
        func readInputPreamp(channel: Int) -> Float? { vm.preampDB[channel] }
        func writeCrossoverBand(channel: Int, localBand: Int, params: FilterParams) {
            vm.writeCrossoverBand(channel: channel, localBand: localBand, params: params)
        }
        func readCrossoverBand(channel: Int, localBand: Int) -> FilterParams? {
            vm.xoverData[channel]?[localBand]
        }
    }

    struct FixedGain: MicrophoneGainControl {
        func hasVolume(_ device: AudioObjectID) -> Bool { false }
        func isVolumeSettable(_ device: AudioObjectID) -> Bool { false }
        func scalar(_ device: AudioObjectID) -> Float? { nil }
        func setScalar(_ device: AudioObjectID, _ value: Float) -> Bool { false }
        func unityScalar(_ device: AudioObjectID) -> Float? { nil }
        func decibels(_ device: AudioObjectID, forScalar scalar: Float) -> Double? { nil }
        func muted(_ device: AudioObjectID) -> Bool? { nil }
        func setMuted(_ device: AudioObjectID, _ muted: Bool) -> Bool { false }
    }

    private var vm: DSPViewModel!
    private var room: Room!
    private var model: RoomCorrectionModel!
    private var journal: URL!

    private func band(_ type: FilterType, _ hz: Float, q: Float = 0.707,
                      gain: Float = 0) -> FilterParams {
        var band = FilterParams()
        band.type = type
        band.freq = hz
        band.q = q
        band.gain = gain
        return band
    }

    /// A stereo pair and a subwoofer both inputs feed, with every gain in the
    /// path set to something, on amplifiers that do not match.
    override func setUp() async throws {
        continueAfterFailure = false
        vm = DSPViewModel(transport: USBDevice(startMonitoring: false))
        // The view model clears this once, on its first turn of the run loop.
        try await Task.sleep(nanoseconds: 100_000_000)
        vm.selectedDevice = DSPiDevice(serial: "TESTDEVICE000000", locationID: 0x1D10_0000)
        let blank = Array(repeating: false, count: 8)
        vm.matrixRouting = Array(repeating: blank, count: MAX_MATRIX_INPUTS)
        vm.matrixInvert = Array(repeating: blank, count: MAX_MATRIX_INPUTS)
        vm.matrixGain = Array(repeating: Array(repeating: Float(0), count: 8),
                              count: MAX_MATRIX_INPUTS)
        for input in 0..<2 {
            vm.matrixRouting[input][input] = true
            vm.matrixRouting[input][7] = true
            vm.matrixGain[input][7] = -3
        }
        vm.outputEnabled = Array(repeating: true, count: 8)
        vm.preampDB[0] = -4
        vm.preampDB[1] = -4
        vm.outputGainDB[1] = -2
        vm.outputGainDB[7] = -5

        room = Room(vm: vm)
        room.gainDb = [0: 0, 1: 5, 7: 14]
        room.speaker = [0: [band(.bw2_hp, 48)],
                        1: [band(.bw2_hp, 48), band(.highShelf, 3000, gain: -1.5)],
                        7: [band(.bw2_hp, 24), band(.bw4_lp, 190)]]
        room.modes = [
            0: [[band(.peaking, 58, q: 6, gain: 8), band(.peaking, 700, q: 2, gain: 3)],
                [band(.peaking, 60, q: 5, gain: 5), band(.peaking, 110, q: 5, gain: -5)],
                [band(.peaking, 58, q: 6, gain: 6)]],
            1: [[band(.peaking, 75, q: 5, gain: -7), band(.peaking, 1500, q: 2, gain: -3)],
                [band(.peaking, 60, q: 6, gain: 6)],
                [band(.peaking, 95, q: 5, gain: 5)]],
            7: [[band(.peaking, 42, q: 6, gain: 9), band(.peaking, 80, q: 5, gain: 6)],
                [band(.peaking, 40, q: 6, gain: 8), band(.peaking, 85, q: 5, gain: 4)],
                [band(.peaking, 42, q: 6, gain: 7), band(.peaking, 70, q: 5, gain: -5)]]]
        room.microphone = [band(.lowShelf, 150, gain: -4)]

        journal = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dspi-wizard-\(UUID().uuidString).json")
        let preparation = DSPiDevicePreparation(vm: vm,
                                                journal: MeasurementStateJournal(url: journal))
        preparation.settleSeconds = 0

        let sentry = MeasurementChainGuard()
        sentry.readVolume = { _ in 1 }
        sentry.readSampleRate = { _ in 48000 }
        let rates = [48000.0]
        let speakers = Speakers(room)
        model = RoomCorrectionModel(
            vm: vm,
            catalog: AudioDeviceCatalog(devices: [
                AudioDeviceInfo(id: 1, uid: "mic", name: "UMIK-1", inputChannels: 1,
                                outputChannels: 0, nominalSampleRate: 48000,
                                supportedSampleRates: rates),
                AudioDeviceInfo(id: 2, uid: "dspi", name: "DSPi", inputChannels: 0,
                                outputChannels: 8, nominalSampleRate: 48000,
                                supportedSampleRates: rates)]),
            levelCheck: LevelCheckController(
                chainGuard: sentry,
                microphoneGain: MicrophoneGain(control: FixedGain())),
            run: MeasurementRun(session: MeasurementSession(
                capture: room, playback: speakers, preparation: preparation)))
        model.microphoneUID = "mic"
        model.sweepSeconds = 3
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: journal)
    }

    // MARK: - Steps

    private func untilIdle() async throws {
        let deadline = Date().addingTimeInterval(120)
        repeat { try await Task.sleep(nanoseconds: 20_000_000) }
        while model.run.isRunning && Date() < deadline
        XCTAssertFalse(model.run.isRunning)
    }

    private func checkLevels() async throws {
        model.run.checkLevels(model: model)
        try await untilIdle()
        XCTAssertNil(model.run.errorMessage)
        room.forget()
    }

    private func measure(positions: Int = 3, from first: Int = 0) async throws {
        for position in first..<positions {
            room.position = position
            model.run.capture(model: model)
            try await untilIdle()
            XCTAssertNil(model.run.errorMessage)
            XCTAssertEqual(model.run.usablePositionCount, position + 1)
        }
        room.position = 0
        await model.run.finish()
    }

    private func apply(_ plans: [ChannelApplyPlan]) async {
        let applier = CorrectionApplier(target: Device(vm), expectedSerial: vm.deviceSerial,
                                        expectedRouting: vm.matrixRouting)
        await applier.apply(plans)
        XCTAssertEqual(applier.state, .applied)
    }

    private func verify(_ plans: [ChannelApplyPlan]) async throws -> CorrectionVerifier {
        let verifier = CorrectionVerifier(session: model.run.session, design: model.design)
        await verifier.verify(plans: plans, model: model)
        XCTAssertEqual(verifier.state, .finished)
        return verifier
    }

    private func shape(_ hz: Double) -> Double {
        let curve = model.design.previewTargetCurve()
        let index = model.design.grid.frequencies.firstIndex { $0 >= hz } ?? curve.count - 1
        return curve[index]
    }

    private func trueLevel(_ input: Int, _ output: Int, _ band: ClosedRange<Double>,
                           crossover: Bool = true) -> Double {
        room.level(input: input, output: output, band: band, crossover: crossover,
                   relativeTo: shape)
    }

    // MARK: - Tests

    func testEachOutputEndsUpAtTheSameLevel() async throws {
        model.mode = .outputChannels
        model.modeChanged()
        model.selectedTargets = [0, 1, 7]
        model.targetRoles[7] = .subwoofer
        vm.xoverData[vm.eqChannel(forOutput: 0)]?[0] = band(.lr4_hp, 100)
        let mids = 200.0...4000.0
        XCTAssertGreaterThan(
            abs(trueLevel(0, 0, mids) - trueLevel(1, 1, mids)), 0.8,
            "fixture check: they start apart")
        let gainsBefore = vm.outputGainDB
        let routingBefore = vm.matrixRouting

        try await checkLevels()
        XCTAssertEqual(vm.matrixRouting, routingBefore, "the check hands the device back")
        XCTAssertTrue(model.levelProblems().isEmpty, "\(model.levelProblems())")
        let levels = [0, 1, 7].compactMap { model.levelCheck.setting(for: $0)?.levelDbfs }
        try await measure()
        XCTAssertEqual(room.heard, Array(repeating: [[0], [1], [7]], count: 3).flatMap { $0 },
                       "one speaker at a time, and none of them twice")
        XCTAssertEqual(20 * log10(Double(room.loudestPeak)), levels.max() ?? 0, accuracy: 0.2)
        XCTAssertEqual(vm.matrixRouting, routingBefore)
        XCTAssertEqual(vm.outputGainDB, gainsBefore)
        XCTAssertEqual(CrossoverPlan.highPassHz(model.liveCrossover(0)), 100,
                       "the crossover is back on")

        guard case .set(let hz) = model.plannedCrossover else {
            return XCTFail("a crossover should be suggested")
        }
        XCTAssertEqual(hz, 80, accuracy: 15)

        XCTAssertTrue(model.quietChannels.isEmpty, "\(model.quietChannels)")
        model.calculate()
        XCTAssertEqual(model.design.fittedChannels, [0, 1, 7], model.design.errorMessage ?? "")
        let plans = model.applyPlans(for: [0, 1, 7])
        await apply(plans)

        for (output, lowPass) in [(0, false), (1, false), (7, true)] {
            let bank = model.liveCrossover(output)
            XCTAssertEqual(lowPass ? CrossoverPlan.lowPassHz(bank)
                                   : CrossoverPlan.highPassHz(bank), hz)
        }
        let left = trueLevel(0, 0, mids), right = trueLevel(1, 1, mids)
        XCTAssertEqual(left, right, accuracy: 0.3)
        // Where both play, with the crossovers out of the way.
        let shared = 60.0...110.0
        let mains = (trueLevel(0, 0, shared, crossover: false)
                     + trueLevel(1, 1, shared, crossover: false)) / 2
        let bass = trueLevel(0, 7, shared, crossover: false)
        print("wizard: L \(left) R \(right) overlap mains \(mains) sub \(bass)")
        XCTAssertEqual(bass, mains, accuracy: 1.0)

        // Verification agrees, crossovers and all.
        var verifier = try await verify(plans)
        var agreement = try XCTUnwrap(verifier.levelAgreement)
        print("verify: \(agreement.deviations) rms \(verifier.results.map(\.rmsDeviationDb))")
        XCTAssertTrue(agreement.passes, agreement.summary)
        XCTAssertTrue(verifier.results.allSatisfy { $0.rmsDeviationDb < 0.5 })
        XCTAssertEqual(model.run.positions.count, 3, "no trace of the verification sweeps")
        XCTAssertEqual(vm.matrixRouting, routingBefore)

        // Someone nudges an amplifier. It is seen, and one adjustment fixes it.
        room.gainDb[1]! += 1.2
        verifier = try await verify(plans)
        agreement = try XCTUnwrap(verifier.levelAgreement)
        XCTAssertEqual(agreement.worstDeviationDb, 1.2, accuracy: 0.2)
        let offsets = agreement.residualOffsets
        let adjusted = plans.map { $0.nudged(by: offsets[$0.speakerIndex] ?? 0) }
        await apply(adjusted)
        verifier = try await verify(adjusted)
        XCTAssertTrue(verifier.levelAgreement?.passes ?? false,
                      verifier.levelAgreement?.summary ?? "")
    }

    /// Measures, calculates and applies, keeping the crossovers there are.
    private func applyFirstCorrection() async throws -> [ChannelApplyPlan] {
        try await measure()
        model.setCrossover(.keep)
        model.calculate()
        let plans = model.applyRun.plans(model)
        await model.applyRun.stub(written: plans, results: [], target: Device(vm))
        XCTAssertEqual(model.applyRun.standing(model), .current)
        return plans
    }

    func testMeasuringAgainNeitherLosesNorDoublesWhatIsApplied() async throws {
        model.mode = .outputChannels
        model.modeChanged()
        model.selectedTargets = [0, 1]
        vm.xoverData[vm.eqChannel(forOutput: 0)]?[0] = band(.lr4_hp, 100)
        let gains = vm.outputGainDB
        let first = try await applyFirstCorrection()
        XCTAssertLessThan(first[0].compensationDb, -1, "fixture check: there is a cut to double")

        // The sweeps switch the crossover off, which is not a change to anything.
        var seen: [RoomCorrectionApplyRun.Standing] = []
        room.onPlay = { [model] in model.map { seen.append($0.applyRun.standing($0)) } }
        try await checkLevels()
        XCTAssertFalse(seen.isEmpty)
        XCTAssertTrue(seen.allSatisfy { $0 == .current }, "\(seen)")
        room.onPlay = nil

        // Other positions make it a correction of something else.
        model.run.setPosition(2, enabled: false)
        XCTAssertTrue(model.design.isStale)
        XCTAssertEqual(model.applyRun.standing(model), .outOfDate)
        model.run.setPosition(2, enabled: true)
        model.calculate()
        XCTAssertEqual(model.applyRun.standing(model), .current)
        model.run.setPosition(2, enabled: false)
        XCTAssertTrue(model.design.isStale)
        model.calculate()
        try await measure(positions: 3, from: 2)
        XCTAssertTrue(model.design.isStale, "a position was added")

        // With the measurements gone there is nothing to apply, but what is on
        // the device can still be bypassed.
        await model.run.startAgain(model: model)
        XCTAssertTrue(model.applyRun.plans(model).isEmpty)
        XCTAssertTrue(model.applyRun.standing(model).isOnDevice)
        XCTAssertNotNil(model.applyRun.comparison)

        try await measure()
        model.calculate()
        let second = model.applyRun.plans(model)
        XCTAssertEqual(second.map(\.originalGainDb), [gains[0], gains[1]])
        for (old, new) in zip(first, second) {
            XCTAssertEqual(new.compensatedGainDb, old.compensatedGainDb, accuracy: 0.5)
        }
    }

    func testLeavingDuringASweepStopsItAndHandsTheDeviceBack() async throws {
        room.takesTime = true
        for mode in [MeasurementMode.inputChannels, .outputChannels] {
            model.mode = mode
            model.modeChanged()
            model.selectedTargets = [0, 1]
            try await checkLevels()
            let routing = vm.matrixRouting

            // The last sweep is the one that would have completed the position.
            for sweeps in [1, 2] {
                room.forget()
                var leaving: Task<Void, Never>?
                room.onPlay = { [model, room] in
                    guard let model, room?.heard.count == sweeps else { return }
                    leaving = Task { await model.run.finish() }
                }
                model.run.capture(model: model)
                try await untilIdle()
                await leaving?.value
                XCTAssertNotNil(leaving)
                XCTAssertEqual(room.heard.count, sweeps, "nothing plays after leaving")
                XCTAssertTrue(model.run.positions.isEmpty)
                XCTAssertNil(model.run.errorMessage)
                XCTAssertFalse(model.run.holdsDevice)
                XCTAssertEqual(vm.matrixRouting, routing)
            }

            // While the device is still being prepared, too.
            room.onPlay = nil
            room.forget()
            model.run.capture(model: model)
            await model.run.finish()
            XCTAssertTrue(room.heard.isEmpty)
            XCTAssertTrue(model.run.positions.isEmpty)
            XCTAssertFalse(model.run.isRunning)
            XCTAssertFalse(model.run.holdsDevice)
            XCTAssertEqual(vm.matrixRouting, routing)
        }
    }

    func testTheCorrectionIsStillThereBetweenPositions() async throws {
        // The corrected input banks stay switched off until the step is left.
        model.mode = .inputChannels
        model.modeChanged()
        model.selectedTargets = [0, 1]
        let gains = vm.preampDB
        _ = try await applyFirstCorrection()

        model.run.setPosition(2, enabled: false)
        room.position = 2
        model.run.capture(model: model)
        try await untilIdle()
        XCTAssertNil(model.run.errorMessage)
        XCTAssertTrue(model.run.holdsDevice)
        XCTAssertEqual(model.applyRun.standing(model), .outOfDate)
        await model.run.finish()
        XCTAssertFalse(model.run.holdsDevice)
        XCTAssertEqual(model.applyRun.standing(model), .outOfDate)

        // An index names something else in the other mode.
        await model.run.startAgain(model: model)
        model.mode = .outputChannels
        model.modeChanged()
        XCTAssertTrue(model.design.fittedChannels.isEmpty)
        XCTAssertEqual(model.baselineInputPreamp(0), gains[0])
    }

    func testAWeakSubwooferIsSeenEarlyAndStillMatched() async throws {
        model.mode = .outputChannels
        model.modeChanged()
        model.selectedTargets = [0, 1, 7]
        model.targetRoles[7] = .subwoofer
        room.gainDb[7]! -= 16

        try await measure(positions: 1)
        let early = try XCTUnwrap(model.quietChannels.first { $0.speakerIndex == 7 })
        XCTAssertEqual(model.quietChannels.count, 1)

        try await measure(positions: 3, from: 1)
        model.calculate()
        let levels = model.levels(for: [0, 1, 7])
        let final = try XCTUnwrap(levels.quiet.first { $0.speakerIndex == 7 })
        print("wizard: weak sub early \(early.deficitDb) final \(final.deficitDb)")
        // From one position and no filters, so only roughly right.
        XCTAssertEqual(early.deficitDb, final.deficitDb, accuracy: 7)

        // Carrying on costs volume, not balance.
        await apply(model.applyPlans(for: [0, 1, 7]))
        let shared = 60.0...110.0
        let mains = (trueLevel(0, 0, shared, crossover: false)
                     + trueLevel(1, 1, shared, crossover: false)) / 2
        XCTAssertEqual(trueLevel(0, 7, shared, crossover: false), mains, accuracy: 1.0)
        XCTAssertEqual(trueLevel(0, 0, 200...4000), trueLevel(1, 1, 200...4000), accuracy: 0.3)
    }

    func testEachInputEndsUpAtTheSameLevel() async throws {
        // Measured as it plays, crossovers included, with the inputs linked:
        // each channel still has to get its own gain.
        let high = band(.lr4_hp, 80), low = band(.lr4_lp, 80)
        vm.xoverData[vm.eqChannel(forOutput: 0)]?[0] = high
        vm.xoverData[vm.eqChannel(forOutput: 1)]?[0] = high
        vm.xoverData[vm.eqChannel(forOutput: 7)]?[0] = low
        var link = ChannelLink()
        link.channels = csTargetMask([0, 1])
        link.settings = [.eq, .gain]
        link.eqBands = ChannelLink.allBands
        link.keep = .gain
        vm.channelLinks = ChannelLinkTable([link])
        model.mode = .inputChannels
        model.modeChanged()
        model.selectedTargets = [0, 1]

        try await checkLevels()
        try await measure()
        XCTAssertEqual(room.heard, Array(repeating: [[0, 7], [1, 7]], count: 3).flatMap { $0 })
        model.calculate()
        XCTAssertEqual(model.design.fittedChannels, [0, 1], model.design.errorMessage ?? "")
        let plans = model.applyPlans(for: [0, 1])
        XCTAssertNotEqual(plans[0].compensatedGainDb, plans[1].compensatedGainDb,
                          "fixture check: different gains")
        await apply(plans)

        let mids = 200.0...4000.0
        XCTAssertEqual(trueLevel(0, 0, mids), trueLevel(1, 1, mids), accuracy: 0.3)
        let verifier = try await verify(plans)
        XCTAssertTrue(verifier.levelAgreement?.passes ?? false,
                      verifier.levelAgreement?.summary ?? "")
    }

    func testANoisyRoomIsHandledWithoutAsking() async throws {
        // A living room, with rumble below hearing that is louder than any of
        // the sweeps. The old check wanted this at full volume or not at all.
        room.rumble = 0.012
        room.infrasonic = 0.1
        room.gainDb = [0: -6, 1: -1, 7: 6]
        model.mode = .outputChannels
        model.modeChanged()
        model.selectedTargets = [0, 1, 7]
        model.targetRoles[7] = .subwoofer

        // Straight to the measurements: the level is found on the way.
        try await measure()
        print("wizard: noisy \(model.levelCheck.findings) loudest \(room.loudestPeak)")
        XCTAssertTrue(model.levelProblems().isEmpty, "\(model.levelProblems())")
        XCTAssertLessThanOrEqual(20 * log10(Double(room.loudestPeak)), -11.9)
        XCTAssertTrue(model.run.positions.allSatisfy(\.isComplete))

        model.calculate()
        await apply(model.applyPlans(for: [0, 1, 7]))
        let left = trueLevel(0, 0, 200...4000), right = trueLevel(1, 1, 200...4000)
        let shared = 60.0...110.0
        let mains = (trueLevel(0, 0, shared, crossover: false)
                     + trueLevel(1, 1, shared, crossover: false)) / 2
        let bass = trueLevel(0, 7, shared, crossover: false)
        print("wizard: noisy L \(left) R \(right) mains \(mains) sub \(bass)")
        XCTAssertEqual(left, right, accuracy: 0.3)
        XCTAssertEqual(bass, mains, accuracy: 1.0)
    }

    func testStoppingTheLevelCheckHandsTheDeviceBack() async throws {
        model.mode = .outputChannels
        model.modeChanged()
        model.selectedTargets = [0, 1, 7]
        let routing = vm.matrixRouting
        room.onPlay = { [model] in model?.run.cancel() }
        model.run.checkLevels(model: model)
        try await untilIdle()
        XCTAssertEqual(room.heard.count, 1, "nothing may play after Stop")
        XCTAssertNil(model.run.errorMessage)
        XCTAssertNil(model.levelCheck.checking)
        XCTAssertEqual(vm.matrixRouting, routing)
    }

    func testADeadAmplifierStopsTheMeasurementAndSaysWhich() async throws {
        room.gainDb[1] = nil
        model.mode = .outputChannels
        model.modeChanged()
        model.selectedTargets = [0, 1]
        model.run.capture(model: model)
        try await untilIdle()
        XCTAssertTrue(model.run.positions.isEmpty)
        XCTAssertTrue(model.run.errorMessage?.contains(model.targetName(1)) ?? false,
                      model.run.errorMessage ?? "nothing said")

        // Switched on, the same button carries on from there.
        room.gainDb[1] = 5
        try await measure(positions: 1)
    }
}
