import AppKit
import CoreAudio
import SwiftUI
import XCTest
@testable import DSPi_Console

/// Renders the Room Correction window headlessly.
///
/// A compiling SwiftUI view is not a working one: a layout that traps, a
/// binding that recurses, or a picker with no valid selection all build fine
/// and fail at first paint. This drives the view to an actual bitmap, which is
/// the cheapest thing that would catch that, and writes it out so the result
/// can be looked at rather than assumed.
@MainActor
final class RoomCorrectionRenderTests: XCTestCase {

    /// One view model and one catalog for the whole class.
    ///
    /// `DSPViewModel()` defaults to the *shared* USB device and installs
    /// listeners, so creating one per test spun up nine of them all talking to
    /// the same hardware. That raced the live-device siggen test, which passed
    /// alone and failed in a full run - the kind of interaction that is
    /// miserable to track down later.
    private static let sharedModel: (vm: DSPViewModel, catalog: AudioDeviceCatalog) = {
        // On its own USBDevice, not AppState.shared.usb. A view model bound to
        // the shared device receives connect callbacks and issues a full
        // parameter fetch - hundreds of control transfers on the same serial
        // queue the live-device tests use.
        (DSPViewModel(transport: USBDevice(startMonitoring: false)),
         AudioDeviceCatalog(startListening: false))
    }()

    private func makeModel() -> RoomCorrectionModel {
        RoomCorrectionModel(vm: Self.sharedModel.vm, catalog: Self.sharedModel.catalog)
    }

    /// Renders in an explicit appearance.
    ///
    /// An offscreen `NSHostingView` inherits no appearance, so without this the
    /// same view rendered dark on one run and light on the next - which made
    /// the images useless as a check and briefly looked like a layout bug.
    /// Pinning it also means both themes get exercised, which the app has to
    /// support anyway.
    private func render(_ view: some View,
                        size: NSSize,
                        name: String,
                        appearance: NSAppearance.Name = .darkAqua) throws -> NSImage {
        // Backed by an opaque layer in the appearance's own window colour.
        //
        // Without this the bitmap has a transparent backdrop, so every
        // semi-transparent fill flattens onto white - which made a correct
        // 12%-grey plot background read as a white slab in dark mode and sent
        // me looking for a bug that was not there.
        let hosting = NSHostingView(rootView: view)
        hosting.appearance = NSAppearance(named: appearance)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.wantsLayer = true
        var backdrop = NSColor.windowBackgroundColor.cgColor
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
            backdrop = NSColor.windowBackgroundColor.cgColor
        }
        hosting.layer?.backgroundColor = backdrop
        hosting.layoutSubtreeIfNeeded()

        let representation = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds),
                                           "view produced no drawable area")
        hosting.cacheDisplay(in: hosting.bounds, to: representation)

        let image = NSImage(size: size)
        image.addRepresentation(representation)

        if let data = representation.representation(using: .png, properties: [:]) {
            let url = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("dspi-render-\(name)-\(appearance.rawValue).png")
            try? data.write(to: url)
            print("rendered \(name) to \(url.path)")
        }
        return image
    }

    /// Not a blank frame, and not a uniform fill either: a view that fails to
    /// lay out often still produces a correctly sized rectangle of background.
    private func assertHasContent(_ image: NSImage, _ label: String) throws {
        let representation = try XCTUnwrap(image.representations.first as? NSBitmapImageRep)
        var colours = Set<UInt32>()
        let width = representation.pixelsWide
        let height = representation.pixelsHigh
        for y in stride(from: 0, to: height, by: 7) {
            for x in stride(from: 0, to: width, by: 7) {
                guard let colour = representation.colorAt(x: x, y: y) else { continue }
                let packed = (UInt32(colour.redComponent * 255) << 16)
                    | (UInt32(colour.greenComponent * 255) << 8)
                    | UInt32(colour.blueComponent * 255)
                colours.insert(packed)
            }
        }
        XCTAssertGreaterThan(colours.count, 8,
                             "\(label) rendered only \(colours.count) distinct colours, "
                             + "which looks like a blank or unlaid-out view")
    }

    func testSetupStepRenders() throws {
        let model = makeModel()
        let image = try render(RoomCorrectionView(model: model),
                               size: NSSize(width: 1180, height: 820),
                               name: "setup")
        try assertHasContent(image, "Setup step")
    }

    func testEveryStepRendersWithoutTrapping() throws {
        // The unbuilt steps still have to render their placeholder rather than
        // crash, or navigating the step list breaks the window.
        for step in RoomCorrectionStep.allCases {
            let model = makeModel()
            model.step = step
            let image = try render(RoomCorrectionView(model: model),
                                   size: NSSize(width: 1180, height: 820),
                                   name: "step-\(step.title.lowercased())")
            try assertHasContent(image, step.title)
        }
    }

    func testSetupRendersWithSpeakersAndCalibrationLoaded() throws {
        // The populated path exercises the speaker rows, the destination
        // picker and the calibration summary, none of which appear in the
        // empty state.
        let model = makeModel()
        model.selectedTargets = [0, 1]
        model.calibration = try? RoomCorrectionCore.Calibration(
            contents: "\"Sens Factor =-1.6dB, SERNO: 7012345\"\n20 0.0\n1000 1.5\n20000 -2.0\n")
        model.calibrationName = "UMIK-1_90deg.txt"

        let image = try render(RoomCorrectionView(model: model),
                               size: NSSize(width: 1180, height: 820),
                               name: "setup-populated")
        try assertHasContent(image, "Populated setup")

        // What the microphone card says about permission, at both sizes.
        for (name, state) in [("ask", MicrophoneAccess.State.notDetermined),
                              ("denied", .denied), ("allowed", .granted)] {
            model.micPermission = state
            for (width, height) in [(900.0, 620.0), (1180.0, 820.0)] {
                let image = try render(RoomCorrectionView(model: model),
                                       size: NSSize(width: width, height: height),
                                       name: "setup-mic-\(name)-\(Int(width))")
                try assertHasContent(image, "Setup (\(name))")
            }
        }
    }

    func testSetupRendersInBothAppearances() throws {
        // Light mode is not an afterthought: a view that only works in dark
        // mode is broken for half the users, and offscreen rendering is the
        // cheapest place to catch white-on-white.
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let model = makeModel()
            model.selectedTargets = [0, 1]
            let image = try render(RoomCorrectionView(model: model),
                                   size: NSSize(width: 1180, height: 820),
                                   name: "setup-theme",
                                   appearance: appearance)
            try assertHasContent(image, "Setup in \(appearance.rawValue)")
        }
    }

    func testInputDomainRendersBassManagedFanout() throws {
        // The 5.1 case: several program channels, each playing through its own
        // speaker and the subwoofer. The row has to make that visible rather
        // than leaving the user to infer it.
        let model = makeModel()
        model.mode = .inputChannels
        model.selectedTargets = [0, 1, 2]
        let image = try render(RoomCorrectionView(model: model),
                               size: NSSize(width: 1180, height: 820),
                               name: "setup-input-domain")
        try assertHasContent(image, "Input domain")
    }

    func testCrossoverPromptRendersBothAnswers() throws {
        // On its own view model: the prompt keys off live crossover data, and
        // writing that into the shared one would make every other render in
        // this class depend on test order.
        for bypassing in [false, true] {
            let vm = DSPViewModel(transport: USBDevice(startMonitoring: false))
            // Five outputs rather than nine, so the prompt lands inside the
            // visible area of a realistic window instead of below the fold,
            // where nothing about it would actually be drawn.
            vm.platformName = "RP2040"
            vm.outputEnabled = Array(repeating: true, count: 8)
            vm.matrixRouting = Array(repeating: Array(repeating: false, count: 8),
                                     count: MAX_MATRIX_INPUTS)
            for input in 0..<2 { vm.matrixRouting[input][input] = true }

            var highPass = FilterParams()
            highPass.type = .lr4_hp
            highPass.freq = 80
            let channel = vm.eqChannel(forOutput: 0)
            vm.xoverData[channel] = Array(repeating: FilterParams(), count: 4)
            vm.xoverData[channel]?[0] = highPass

            let model = RoomCorrectionModel(vm: vm, catalog: Self.sharedModel.catalog)
            model.mode = .outputChannels
            model.selectedTargets = [0, 1]
            // The expanded state is the one that matters: it is several lines
            // of warning inside a row, and it is where a layout gives out.
            if !bypassing { model.keepCrossoverOutputs = [0] }

            vm.selectedDevice = DSPiDevice(serial: "TESTDEVICE000000", locationID: 0x1D10_0000)
            for (width, height) in [(1180.0, 1000.0), (900.0, 1000.0)] {
                let image = try render(
                    RoomCorrectionView(model: model),
                    size: NSSize(width: width, height: height),
                    name: "setup-crossover-\(bypassing ? "off" : "on")-\(Int(width))")
                try assertHasContent(image, "Crossover prompt (bypassing: \(bypassing))")
            }
        }
    }

    func testLevelCheckRendersThroughItsWholeSequence() throws {
        typealias Finding = LevelCheckController.Finding
        let good = Finding(setting: SweepSetting(levelDbfs: -27, seconds: 8), problem: nil)
        let states: [(String, [Int: Finding], Int?)] = [
            ("fresh", [:], nil),
            ("running", [0: good], 1),
            ("ready", [0: good, 1: good], nil),
            ("noisy", [0: good, 1: Finding(
                setting: SweepSetting(levelDbfs: -12, seconds: 16),
                problem: .noisy(belowHz: 63, volumeDb: 4.2))], nil),
            ("not-heard", [0: good, 1: Finding(
                setting: SweepSetting(levelDbfs: -12, seconds: 8), problem: .notHeard)], nil),
        ]
        for (name, findings, checking) in states {
            let controller = LevelCheckController()
            controller.stub(findings, checking: checking)
            let model = RoomCorrectionModel(vm: Self.sharedModel.vm,
                                            catalog: Self.sharedModel.catalog,
                                            levelCheck: controller)
            model.step = .levelCheck
            model.selectedTargets = [0, 1]

            for (width, height) in [(1180.0, 820.0), (900.0, 620.0)] {
                let image = try render(RoomCorrectionView(model: model),
                                       size: NSSize(width: width, height: height),
                                       name: "levelcheck-\(name)-\(Int(width))")
                try assertHasContent(image, "Level check (\(name))")
            }
        }
    }

    private final class SilentCapture: AudioCaptureBackend {
        var isRunning = false
        var sampleRate: Double = 48000
        var overloadCount = 0
        func start(device: AudioDeviceInfo, channelIndex: Int) throws {}
        func stop() -> [Float] { [] }
        func peakAndReset() -> Float { 0 }
    }

    private final class SilentPlayback: AudioPlaybackBackend {
        var isRunning = false
        var underrunCount = 0
        func play(samples: [Float], device: AudioDeviceInfo, channelIndex: Int,
                  completion: @escaping (Result<Void, Error>) -> Void) throws {}
        func stop() {}
    }

    func testMeasurementsStepRendersEmptyAndPopulated() throws {
        // The populated state is the one worth looking at: a progress track, a
        // captured list with a failed row and its retry, all stacked.
        for populated in [false, true] {
            let run = MeasurementRun(session: MeasurementSession(capture: SilentCapture(),
                                                                 playback: SilentPlayback(),
                                                                 preparation: NoPreparation()))
            if populated {
                run.session.stubPositions([
                    .init(name: "Listening seat", measurements: [
                        stubMeasurement(speaker: 0, usable: true),
                        stubMeasurement(speaker: 1, usable: true),
                    ], weight: 3),
                    .init(name: "Left of centre", measurements: [
                        stubMeasurement(speaker: 0, usable: true),
                        stubMeasurement(speaker: 1, usable: false),
                    ], weight: 2),
                ])
            }

            let model = RoomCorrectionModel(vm: Self.sharedModel.vm,
                                            catalog: Self.sharedModel.catalog,
                                            run: run)
            model.step = .measurements
            model.selectedTargets = [0, 1]

            let image = try render(RoomCorrectionView(model: model),
                                   size: NSSize(width: 1180, height: 820),
                                   name: "measurements-\(populated ? "populated" : "empty")")
            try assertHasContent(image, "Measurements (populated: \(populated))")
        }
    }

    private func stubMeasurement(speaker: Int,
                                 usable: Bool) -> MeasurementSession.SpeakerMeasurement {
        var quality = CaptureQuality()
        quality.peakDbfs = -12
        return MeasurementSession.SpeakerMeasurement(
            speakerIndex: speaker,
            magnitudesDb: usable ? [Double](repeating: 0, count: 8) : [],
            quality: quality,
            verdict: usable ? .pass
                            : .fail(["Too close to the noise floor to use."]),
            latencySeconds: 0.01)
    }

    private final class NoPreparation: DevicePreparing {
        func prepare(mode: MeasurementMode, correctedChannels: [Int]) async throws {}
        func restore() async {}
    }

    func testTargetStepRendersEachPresetAndTheAdvancedControls() throws {
        // The plot is the point of this step, so every preset gets drawn - a
        // curve that goes off the top of its box is a layout failure that only
        // shows up in the picture.
        for preset in RoomCorrectionCore.TargetPreset.allCases {
            let model = RoomCorrectionModel(vm: Self.sharedModel.vm,
                                            catalog: Self.sharedModel.catalog)
            model.step = .target
            model.design.preset = preset
            if preset == .bassWarm {
                model.design.addAnchor(freqHz: 45, gainDb: 4)
                model.design.addAnchor(freqHz: 3000, gainDb: -2)
            }

            let image = try render(RoomCorrectionView(model: model),
                                   size: NSSize(width: 1180, height: 820),
                                   name: "target-\(preset.displayName.lowercased())")
            try assertHasContent(image, "Target (\(preset.displayName))")
        }
    }

    func testResultsStepRendersAFittedCorrection() throws {
        // Three traces, a verdict, cautions and a filter table. Worth drawing:
        // a curve that leaves its box or a table that does not line up only
        // shows up in the picture.
        let run = MeasurementRun(session: MeasurementSession(capture: SilentCapture(),
                                                             playback: SilentPlayback(),
                                                             preparation: NoPreparation()))
        let model = RoomCorrectionModel(vm: Self.sharedModel.vm,
                                        catalog: Self.sharedModel.catalog,
                                        run: run)
        model.step = .results
        model.selectedTargets = [0]

        // A room with a broad suckout and a peak, which is what a correction
        // has to look plausible against.
        let grid = model.design.grid
        let magnitudes = grid.frequencies.map { hz -> Double in
            let dip = -8.0 * exp(-pow(log2(hz / 65.0), 2))
            let peak = 5.0 * exp(-pow(log2(hz / 180.0) * 1.5, 2))
            return dip + peak
        }
        run.session.stubPositions((0..<3).map { index in
            .init(name: "Position \(index + 1)",
                  measurements: [MeasurementSession.SpeakerMeasurement(
                    speakerIndex: 0,
                    magnitudesDb: magnitudes.map { $0 + Double(index) * 0.4 },
                    quality: CaptureQuality(),
                    verdict: .pass,
                    latencySeconds: 0.01)],
                  weight: index == 0 ? 3 : 1)
        })
        model.design.recompute(from: run.session, channels: [0],
                               sampleRateHz: 48000, platform: .rp2350)
        XCTAssertFalse(model.design.fittedChannels.isEmpty,
                       model.design.errorMessage ?? "nothing fitted")

        let image = try render(RoomCorrectionView(model: model),
                               size: NSSize(width: 1180, height: 820),
                               name: "results")
        try assertHasContent(image, "Results")
    }

    func testMeasurementChartRendersAsPositionsAccumulate() throws {
        // The point of the chart is convergence, so it is drawn at each stage:
        // empty, one position, two (average appears), four (spread band).
        for count in [0, 1, 2, 4] {
            let run = MeasurementRun(session: MeasurementSession(capture: SilentCapture(),
                                                                 playback: SilentPlayback(),
                                                                 preparation: NoPreparation()))
            let model = RoomCorrectionModel(vm: Self.sharedModel.vm,
                                            catalog: Self.sharedModel.catalog,
                                            run: run)
            model.step = .measurements
            model.selectedTargets = [0, 1]

            let grid = model.design.grid
            if count > 0 {
                run.session.stubPositions((0..<count).map { index in
                    let drift = Double(index)
                    let magnitudes = grid.frequencies.map { hz -> Double in
                        75.0
                            + 9.0 * exp(-pow(log2(hz / (48.0 + drift * 3)) * 12, 2))
                            - 7.0 * exp(-pow(log2(hz / (95.0 - drift * 4)) * 9, 2))
                            - 2.0 * log2(hz / 1000.0)
                            + drift * 0.6
                    }
                    return .init(name: "Position \(index + 1)",
                                 measurements: [0, 1].map { speaker in
                                     MeasurementSession.SpeakerMeasurement(
                                        speakerIndex: speaker,
                                        magnitudesDb: magnitudes.map { $0 + Double(speaker) },
                                        quality: CaptureQuality(),
                                        verdict: .pass,
                                        latencySeconds: 0.01)
                                 },
                                 weight: index == 0 ? 3 : 1)
                })
            }

            let image = try render(RoomCorrectionView(model: model),
                                   size: NSSize(width: 1180, height: 820),
                                   name: "measurements-chart-\(count)")
            try assertHasContent(image, "Measurement chart (\(count) positions)")
        }
    }

    func testTargetStepRendersPointsCurtainsAndMeasuredResponse() throws {
        // The interactive plot: curtains dragged in, both shelf handles, three
        // points on the curve, and measured responses underneath. Worth
        // drawing - a handle off its curve or a gradient covering the plot only
        // shows up in the picture.
        let run = MeasurementRun(session: MeasurementSession(capture: SilentCapture(),
                                                             playback: SilentPlayback(),
                                                             preparation: NoPreparation()))
        let model = RoomCorrectionModel(vm: Self.sharedModel.vm,
                                        catalog: Self.sharedModel.catalog,
                                        run: run)
        model.step = .target
        model.selectedTargets = [0, 1]

        let grid = model.design.grid
        run.session.stubPositions((0..<3).map { index in
            let drift = Double(index)
            let magnitudes = grid.frequencies.map { hz -> Double in
                75.0 + 8.0 * exp(-pow(log2(hz / (52.0 + drift * 4)) * 10, 2))
                     - 6.0 * exp(-pow(log2(hz / 110.0) * 8, 2))
                     - 2.5 * log2(hz / 1000.0)
            }
            return .init(name: "P\(index)",
                         measurements: [0, 1].map { speaker in
                             MeasurementSession.SpeakerMeasurement(
                                speakerIndex: speaker,
                                magnitudesDb: magnitudes.map { $0 + Double(speaker) * 2 },
                                quality: CaptureQuality(), verdict: .pass,
                                latencySeconds: 0.01)
                         },
                         weight: 1)
        })

        model.design.preset = .natural
        model.design.target.lowCurtainHz = 32
        model.design.target.highCurtainHz = 12000
        model.design.target.bassGainDb = 4
        model.design.target.bassTransitionHz = 90
        model.design.target.trebleGainDb = -2
        model.design.target.trebleTransitionHz = 6000
        model.design.addAnchor(atHz: 220, curveValueDb: -3)
        model.design.addAnchor(atHz: 1200, curveValueDb: 2)

        // Both appearances: the curtain veil darkens the plot, which behaves
        // very differently over a light background than a dark one.
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let image = try render(RoomCorrectionView(model: model),
                                   size: NSSize(width: 1180, height: 820),
                                   name: "target-interactive",
                                   appearance: appearance)
            try assertHasContent(image, "Interactive target (\(appearance.rawValue))")
        }
    }

    func testApplyStepRendersTheChecklistAndOutcomes() async throws {
        let run = MeasurementRun(session: MeasurementSession(capture: SilentCapture(),
                                                             playback: SilentPlayback(),
                                                             preparation: NoPreparation()))
        let model = RoomCorrectionModel(vm: Self.sharedModel.vm,
                                        catalog: Self.sharedModel.catalog,
                                        run: run)
        model.step = .apply
        model.mode = .outputChannels
        model.selectedTargets = [0, 1]

        let grid = model.design.grid
        let magnitudes = grid.frequencies.map { hz -> Double in
            75.0 + 7.0 * exp(-pow(log2(hz / 58.0) * 10, 2))
                 - 5.0 * exp(-pow(log2(hz / 130.0) * 8, 2))
                 - 2.0 * log2(hz / 1000.0)
        }
        run.session.stubPositions((0..<3).map { index in
            .init(name: "P\(index)",
                  measurements: [0, 1].map { speaker in
                      MeasurementSession.SpeakerMeasurement(
                        speakerIndex: speaker,
                        magnitudesDb: magnitudes.map { $0 + Double(speaker) },
                        quality: CaptureQuality(), verdict: .pass,
                        latencySeconds: 0.01)
                  },
                  weight: 1)
        })
        model.design.recompute(from: run.session, channels: [0, 1],
                               sampleRateHz: 48000, platform: .rp2350)
        XCTAssertFalse(model.design.fittedChannels.isEmpty,
                       model.design.errorMessage ?? "nothing fitted")

        let image = try render(RoomCorrectionView(model: model),
                               size: NSSize(width: 1080, height: 820),
                               name: "apply")
        try assertHasContent(image, "Apply")

        // The same, for a pair that shares its EQ and will have to stop.
        var link = ChannelLink()
        link.channels = csTargetMask(model.applyRun.plans(model).map(\.destinationChannel))
        link.settings = .eq
        link.eqBands = ChannelLink.allBands
        let links = model.vm.channelLinks
        model.vm.channelLinks = ChannelLinkTable([link])
        for (width, height) in [(900.0, 620.0), (1180.0, 820.0)] {
            let image = try render(RoomCorrectionView(model: model),
                                   size: NSSize(width: width, height: height),
                                   name: "apply-linked-\(Int(width))")
            try assertHasContent(image, "Apply (linked)")
        }
        model.vm.channelLinks = links

        // What follows a successful write, which no test can reach by pressing
        // buttons: applied, then verified with one channel a little off.
        let results = [0, 1].map { speaker in
            let predicted = zip(model.design.curve(.powerAverage, channel: speaker),
                                model.design.curve(.correction, channel: speaker)).map(+)
            return VerificationResult(
                speakerIndex: speaker,
                measuredDb: predicted.enumerated().map { $1 + 1.2 * sin(Double($0) / 30) },
                predictedDb: predicted,
                targetDb: model.design.curve(.target, channel: speaker),
                worstDeviationDb: 2.1, rmsDeviationDb: 0.9, levelErrorDb: Double(speaker) * 0.8)
        }
        // With a DSPi, or the page would rightly say it is not there.
        let vm = model.vm
        let before = (vm.selectedDevice, vm.channelData, vm.outputGainDB)
        defer { (vm.selectedDevice, vm.channelData, vm.outputGainDB) = before }
        vm.selectedDevice = DSPiDevice(serial: "TESTDEVICE000000", locationID: 0x1D10_0000)
        model.captureGainBaselineIfNeeded()
        for (name, results) in [("applied", []), ("verified", results)] {
            model.applyRun.selected = [0, 1]
            await model.applyRun.stub(written: model.applyRun.plans(model), results: results,
                                target: LevelMatchingWizardTests.Device(vm))
            for (width, height) in [(900.0, 620.0), (1180.0, 820.0)] {
                let image = try render(
                    RoomCorrectionView(model: model),
                    size: NSSize(width: width, height: height),
                    name: "apply-\(name)-\(Int(width))")
                try assertHasContent(image, "Apply (\(name))")
            }
        }

        // What else can become of it, each undone before the next.
        func draw(_ name: String, _ standing: RoomCorrectionApplyRun.Standing) throws {
            XCTAssertEqual(model.applyRun.standing(model), standing, name)
            for (width, height) in [(900.0, 620.0), (1180.0, 820.0)] {
                let image = try render(RoomCorrectionView(model: model),
                                       size: NSSize(width: width, height: height),
                                       name: "apply-\(name)-\(Int(width))")
                try assertHasContent(image, "Apply (\(name))")
            }
        }
        vm.outputGainDB[0] += 1
        try draw("replaced", .replaced)
        vm.outputGainDB[0] -= 1
        await model.applyRun.comparison?.setBypassed(true)
        try draw("bypassed", .bypassed)
        await model.applyRun.comparison?.setBypassed(false)
        run.setPosition(2, enabled: false)
        try draw("stale", .outOfDate)
        await run.startAgain(model: model)
        try draw("discarded", .outOfDate)
    }

    func testABassManagedPairRendersFromMeasurementsToApply() throws {
        // Every step that says something about levels or the crossover, with
        // the most to say: a quiet speaker, a subwoofer and a new crossover.
        let vm = DSPViewModel(transport: USBDevice(startMonitoring: false))
        vm.outputEnabled = Array(repeating: true, count: 8)
        vm.matrixRouting = Array(repeating: Array(repeating: false, count: 8),
                                 count: MAX_MATRIX_INPUTS)
        for input in 0..<2 {
            vm.matrixRouting[input][input] = true
            vm.matrixRouting[input][7] = true
        }
        let run = MeasurementRun(session: MeasurementSession(capture: SilentCapture(),
                                                             playback: SilentPlayback(),
                                                             preparation: NoPreparation()))
        let model = RoomCorrectionModel(vm: vm, catalog: Self.sharedModel.catalog, run: run)
        model.mode = .outputChannels
        model.modeChanged()
        model.selectedTargets = [0, 1, 7]
        model.targetRoles[7] = .subwoofer

        func magnitudes(_ output: Int, _ hz: Double) -> Double {
            let mode = 7 * exp(-pow(log2(hz / 58) * 5, 2))
            if output == 7 {
                return 82 + mode - 12 * log2(1 + pow(hz / 190, 4)) - 8 * log2(1 + pow(22 / hz, 4))
            }
            return (output == 1 ? 70 : 75) + mode - 6 * log2(1 + pow(48 / hz, 4))
        }
        run.session.stubPositions((0..<3).map { index in
            .init(name: "Position \(index + 1)", measurements: [0, 1, 7].map { output in
                MeasurementSession.SpeakerMeasurement(
                    speakerIndex: output,
                    magnitudesDb: run.session.grid.frequencies.map { magnitudes(output, $0) },
                    quality: CaptureQuality(), verdict: .pass, latencySeconds: 0.01)
            }, weight: 1)
        })
        XCTAssertEqual(model.quietChannels.map(\.speakerIndex), [1])
        model.calculate()
        XCTAssertEqual(model.design.fittedChannels, [0, 1, 7], model.design.errorMessage ?? "")
        // It measures 10 dB above the speaker it has to match, so holding the
        // speakers back would mean its filters threw that level away.
        let levels = model.levels(for: [0, 1, 7])
        XCTAssertEqual(levels.quiet.map(\.speakerIndex), [1])
        XCTAssertEqual(levels.setting(for: 1)?.matchDb ?? .infinity, 0, accuracy: 1e-9)

        for step in [RoomCorrectionStep.setup, .measurements, .crossover, .target, .results,
                     .apply] {
            model.step = step
            for size in [NSSize(width: 1180, height: 820), NSSize(width: 900, height: 620)] {
                let image = try render(RoomCorrectionView(model: model), size: size,
                                       name: "levels-\(step.title.lowercased())-\(Int(size.width))")
                try assertHasContent(image, step.title)
            }
        }
    }

    // MARK: - Every state, at the smallest size

    /// The window as it opens at its smallest, and tall enough at the same
    /// width to show what is below the fold.
    private func drawSmallest(_ view: some View, _ name: String) throws {
        for (height, suffix) in [(620.0, ""), (1500.0, "-all")] {
            let image = try render(view, size: NSSize(width: 900, height: height),
                                   name: "state-\(name)\(suffix)")
            try assertHasContent(image, name)
        }
    }

    /// Two speakers and a subwoofer, with a microphone and a DSPi to play to.
    private func makeRig(levelCheck: LevelCheckController? = nil,
                         connected: Bool = true) -> RoomCorrectionModel {
        let vm = DSPViewModel(transport: USBDevice(startMonitoring: false))
        // It clears the selection on its first turn of the run loop.
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        vm.platformName = "RP2350"
        vm.outputEnabled = Array(repeating: true, count: 8)
        vm.matrixRouting = Array(repeating: Array(repeating: false, count: 8),
                                 count: MAX_MATRIX_INPUTS)
        for input in 0..<2 {
            vm.matrixRouting[input][input] = true
            vm.matrixRouting[input][7] = true
        }
        vm.selectedDevice = connected
            ? DSPiDevice(serial: "E6614C311B4A6F2A", locationID: 0x1D10_0000) : nil
        func device(_ id: AudioObjectID, _ name: String, _ inputs: Int, _ outputs: Int)
            -> AudioDeviceInfo {
            AudioDeviceInfo(id: id, uid: name, name: name, inputChannels: inputs,
                            outputChannels: outputs, nominalSampleRate: 48000,
                            supportedSampleRates: [48000])
        }
        let catalog = AudioDeviceCatalog(
            devices: [device(901, "Umik-1  Gain: 18dB", 2, 0)]
                + (connected ? [device(902, "DSPi 8 Channel", 0, 8)] : []))
        let run = MeasurementRun(session: MeasurementSession(capture: SilentCapture(),
                                                             playback: SilentPlayback(),
                                                             preparation: NoPreparation()))
        let model = RoomCorrectionModel(vm: vm, catalog: catalog,
                                        levelCheck: levelCheck, run: run)
        model.micPermission = .granted
        model.microphoneUID = "Umik-1  Gain: 18dB"
        model.mode = .outputChannels
        model.modeChanged()
        model.selectedTargets = [0, 1, 7]
        model.targetRoles[7] = .subwoofer
        return model
    }

    private func measure(_ model: RoomCorrectionModel, positions: Int = 3, quietDb: Double = 0,
                         failing: Bool = false) {
        let session = model.run.session
        func magnitudes(_ output: Int, _ hz: Double) -> Double {
            let mode = 7 * exp(-pow(log2(hz / 58) * 5, 2)) - 5 * exp(-pow(log2(hz / 130) * 6, 2))
            if output == 7 {
                return 78 + mode - 12 * log2(1 + pow(hz / 190, 4)) - 8 * log2(1 + pow(22 / hz, 4))
            }
            return 75 - (output == 1 ? quietDb : 0) + mode - 6 * log2(1 + pow(48 / hz, 4))
        }
        session.stubPositions((0..<positions).map { index in
            .init(name: "Position \(index + 1)", measurements: [0, 1, 7].map { output in
                let isBad = failing && index == 1 && output == 1
                return MeasurementSession.SpeakerMeasurement(
                    speakerIndex: output,
                    magnitudesDb: isBad ? [] : session.grid.frequencies.map {
                        magnitudes(output, $0) + Double(index) * 0.5
                    },
                    quality: CaptureQuality(),
                    verdict: isBad ? .fail(["Too close to the noise floor to use."]) : .pass,
                    latencySeconds: 0.01)
            }, weight: index == 0 ? 3 : index == 1 ? 2 : 1)
        })
    }

    func testSetupAtItsSmallestInEveryState() throws {
        func draw(_ name: String, _ change: (RoomCorrectionModel) -> Void) throws {
            let model = makeRig()
            change(model)
            try drawSmallest(RoomCorrectionView(model: model)
                .environment(\.rcOpensSections, true), "setup-\(name)")
        }
        try drawSmallest(RoomCorrectionView(model: makeRig(connected: false)), "setup-no-device")
        try draw("ready") { _ in }
        try draw("nothing-selected") { $0.selectedTargets = [] }
        try draw("microphone-ask") { $0.micPermission = .notDetermined }
        try draw("microphone-off") { $0.micPermission = .denied }
        try draw("microphone-restricted") { $0.micPermission = .restricted }
        try draw("several") { $0.microphoneUID = nil; $0.selectedTargets = [] }
        try draw("inputs") {
            $0.mode = .inputChannels
            $0.modeChanged()
            $0.selectedTargets = [0, 1]
        }
        try draw("unavailable") {
            $0.vm.outputEnabled[5] = false
            $0.vm.outputEnabled[6] = false
        }
        try draw("locked") { measure($0) }
        try draw("calibrated") {
            $0.calibration = try? RoomCorrectionCore.Calibration(
                contents: "\"Sens Factor =-1.6dB, SERNO: 7012345\"\n50 0.0\n1000 1.5\n16000 -2.0\n")
            $0.calibrationName = "7012345_90deg_calibration_file.txt"
        }
        try draw("calibration-failed") {
            $0.calibrationError = "This file has no calibration points in it."
        }
        try draw("crossovers") {
            var highPass = FilterParams()
            highPass.type = .lr4_hp
            highPass.freq = 80
            var tweeter = highPass
            tweeter.freq = 2500
            for (output, band) in [(0, highPass), (1, tweeter)] {
                let channel = $0.vm.eqChannel(forOutput: output)
                $0.vm.xoverData[channel] = [band] + Array(repeating: FilterParams(), count: 3)
            }
            $0.driverOutputs = [1, 2]
            $0.selectedTargets = [0, 1, 2, 7]
        }
    }

    func testLevelCheckAtItsSmallestInEveryState() throws {
        typealias Finding = LevelCheckController.Finding
        let good = Finding(setting: SweepSetting(levelDbfs: -27, seconds: 8), problem: nil)
        func draw(_ name: String, _ findings: [Int: Finding], checking: Int? = nil,
                  _ change: (RoomCorrectionModel) -> Void = { _ in }) throws {
            let check = LevelCheckController(
                microphoneGain: MicrophoneGain(control: LevelMatchingWizardTests.FixedGain()))
            let model = makeRig(levelCheck: check)
            // After the rig, which forgets every level as it sets the mode.
            check.stub(findings, checking: checking, microphoneUID: model.microphoneUID)
            model.step = .levelCheck
            change(model)
            try drawSmallest(RoomCorrectionView(model: model), "level-\(name)")
        }
        try draw("fresh", [:])
        try draw("nothing-selected", [:]) { $0.selectedTargets = [] }
        try draw("blocked", [:]) { $0.microphoneUID = nil }
        try draw("running", [0: good], checking: 1) { $0.run.stub(isRunning: true) }
        try draw("ready", [0: good, 1: good, 7: good])
        try draw("problems", [
            0: Finding(setting: SweepSetting(levelDbfs: -12, seconds: 16),
                       problem: .noisy(belowHz: 63, volumeDb: 4.2)),
            1: Finding(setting: SweepSetting(levelDbfs: -12, seconds: 8), problem: .notHeard),
            7: good]) {
            _ = $0.levelCheck.chainProblem(before: $0.microphone!, hasMeasurements: false)
        }
        try draw("start-again", [0: good, 1: good, 7: good]) {
            measure($0)
            $0.run.stub(isRunning: false, error: "The microphone gain has changed. Put it back, "
                            + "or discard the measurements and start again.", needsFreshStart: true)
        }
    }

    func testMeasurementsAtTheirSmallestInEveryState() throws {
        func draw(_ name: String, _ change: (RoomCorrectionModel) -> Void) throws {
            let model = makeRig()
            model.step = .measurements
            change(model)
            try drawSmallest(RoomCorrectionView(model: model), "measure-\(name)")
        }
        try draw("empty") { _ in }
        try draw("blocked") { $0.microphoneUID = nil }
        try draw("running") { measure($0, positions: 1); $0.run.stub(isRunning: true) }
        try draw("one") { measure($0, positions: 1) }
        try draw("failed") { measure($0, failing: true) }
        try draw("quiet") { measure($0, positions: 1, quietDb: 6) }
        try draw("many") { measure($0, positions: 7) }
        try draw("start-again") {
            measure($0)
            $0.run.stub(isRunning: false, error: "The positions so far were measured with a "
                            + "different microphone. Choose it again, or discard them and start "
                            + "again.", needsFreshStart: true)
        }
    }

    func testCrossoverAndTargetAtTheirSmallestInEveryState() throws {
        func draw(_ name: String, _ change: (RoomCorrectionModel) -> Void) throws {
            let model = makeRig()
            model.step = .crossover
            change(model)
            try drawSmallest(RoomCorrectionView(model: model)
                .environment(\.rcOpensSections, true), name)
        }
        try draw("crossover-unmeasured") { _ in }
        try draw("crossover-suggested") { measure($0) }
        try draw("crossover-moved") { measure($0); $0.setCrossover(.set(hz: 45)) }
        try draw("crossover-kept") { measure($0); $0.setCrossover(.keep) }

        try draw("target-unmeasured") { $0.step = .target }
        try draw("target-measured") { measure($0); $0.step = .target }
        try draw("target-stale") {
            measure($0)
            $0.calculate()
            $0.design.target.bassGainDb = 5
            $0.step = .target
        }

        // With a point selected, which only a click on the graph can do.
        let model = makeRig()
        measure(model)
        model.design.target.trebleGainDb = -3.5
        model.design.addAnchor(atHz: 1200, curveValueDb: 4)
        try drawSmallest(RoomCorrectionTargetView(model: model,
                                                  selectedAnchor: model.design.anchors.first?.id)
            .frame(width: 679).frame(width: 900, alignment: .trailing), "target-point")
    }

    func testResultsAtTheirSmallestInEveryState() throws {
        // Calculating is the slow part, so states share one where they can.
        func rig(quietDb: Double = 0) -> RoomCorrectionModel {
            let model = makeRig()
            model.step = .results
            measure(model, quietDb: quietDb)
            model.calculate()
            XCTAssertEqual(model.design.fittedChannels, [0, 1, 7])
            return model
        }
        func draw(_ name: String, _ model: RoomCorrectionModel,
                  _ change: (RoomCorrectionModel) -> Void = { _ in }) throws {
            change(model)
            try drawSmallest(RoomCorrectionView(model: model)
                .environment(\.rcOpensSections, true), "results-\(name)")
        }
        try draw("none", makeRig()) { $0.step = .results }
        try draw("quiet", rig(quietDb: 6)) { $0.subwooferLevelDb = 2 }
        let model = rig()
        try draw("calculated", model)
        try draw("unmatched", model) { $0.matchChannelLevels = false }
        model.matchChannelLevels = true
        try draw("stale", model) { $0.design.target.bassGainDb = 5 }
        try draw("unused", model) { model in
            (0..<3).forEach { model.run.setPosition($0, enabled: false) }
        }
    }

    func testApplyAtItsSmallestInEveryState() async throws {
        typealias Change = (RoomCorrectionModel) async -> Void
        // Calculating is the slow part, so the states share one correction.
        func calculated() -> RoomCorrectionModel {
            let model = makeRig()
            model.step = .apply
            measure(model)
            model.calculate()
            model.captureGainBaselineIfNeeded()
            return model
        }
        func draw(_ name: String, _ model: RoomCorrectionModel, _ change: Change) async throws {
            await change(model)
            try drawSmallest(RoomCorrectionView(model: model), "apply-\(name)")
        }

        let fresh = calculated()
        try await draw("ready", fresh) { _ in }
        try await draw("part", fresh) { $0.applyRun.selected = [0, 1] }
        fresh.applyRun.selected = [0, 1, 7]
        try await draw("writing", fresh) {
            $0.applyRun.stub(state: .applying(channel: 1, of: 3))
        }
        try await draw("refused", fresh) {
            $0.applyRun.stub(state: .refused(reason: "The routing changed since this was calculated."))
        }
        try await draw("rolled-back", fresh) {
            $0.applyRun.stub(state: .rolledBack(reason: "Output 2 did not read back correctly."))
        }
        fresh.applyRun.stub(state: .idle)
        try await draw("no-device", fresh) { $0.vm.selectedDevice = nil }

        let applied = calculated()
        let written = applied.applyRun.plans(applied)
        let microphone = applied.microphoneUID
        let device = LevelMatchingWizardTests.Device(applied.vm)
        /// Every state starts from the correction as it was just written.
        func drawApplied(_ name: String, verified: Bool = false,
                         _ change: Change = { _ in }) async throws {
            applied.microphoneUID = microphone
            applied.applyRun.selected = [0, 1, 7]
            let results = (verified ? [0, 1, 7] : []).map { speaker -> VerificationResult in
                let predicted = zip(applied.design.curve(.powerAverage, channel: speaker),
                                    applied.design.curve(.correction, channel: speaker)).map(+)
                return VerificationResult(
                    speakerIndex: speaker,
                    measuredDb: predicted.enumerated().map { $1 + sin(Double($0) / 30) },
                    predictedDb: predicted,
                    targetDb: applied.design.curve(.target, channel: speaker),
                    worstDeviationDb: 2.1, rmsDeviationDb: 0.9,
                    levelErrorDb: speaker == 1 ? 0.8 : 0)
            }
            await applied.applyRun.stub(written: written, results: results, target: device)
            applied.applyRun.stub(state: .applied)
            XCTAssertEqual(applied.applyRun.standing(applied), .current, name)
            try await draw(name, applied, change)
        }
        try await drawApplied("saved")
        try await drawApplied("no-microphone") { $0.microphoneUID = nil }
        try await drawApplied("bypassed") { await $0.applyRun.comparison?.setBypassed(true) }
        try await drawApplied("changed") { $0.applyRun.selected = [0, 1] }
        try await drawApplied("replaced") { $0.vm.outputGainDB[0] += 1 }
        try await drawApplied("verifying") {
            $0.applyRun.stub(state: .applied, verifying: .sweeping(speaker: 1, done: 1, of: 3))
        }
        try await drawApplied("verify-failed") {
            $0.applyRun.stub(state: .applied, verifying: .failed("The microphone was unplugged."))
        }
        try await drawApplied("verified", verified: true)
        try await drawApplied("unsaved") {
            $0.vm.saving.apply(DeviceSaveState(flags: .soundChanged))
        }
        // Last, since only calculating again would undo them.
        try await drawApplied("stale") { $0.design.target.bassGainDb = 5 }
        try await draw("discarded", applied) { await $0.run.startAgain(model: $0) }
    }

    func testWindowMinimumSizeStillRenders() throws {
        // The window allows 900x620; the layout must survive its own minimum.
        let model = makeModel()
        model.selectedTargets = [0, 1, 2]
        let image = try render(RoomCorrectionView(model: model),
                               size: NSSize(width: 900, height: 620),
                               name: "setup-minimum")
        try assertHasContent(image, "Minimum size")
    }
}
