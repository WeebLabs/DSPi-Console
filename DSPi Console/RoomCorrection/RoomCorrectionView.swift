import AppKit
import SwiftUI

// MARK: - Window

/// Room Correction lives in its own window, like the other tools, but is
/// larger and resizable: the graph is the workspace here rather than an
/// illustration beside the controls, so a fixed narrow column would defeat it.
final class RoomCorrectionWindowController: NSObject, ObservableObject {
    private var window: NSWindow?
    @Published var isVisible: Bool = false

    @MainActor
    func show(vm: DSPViewModel) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            isVisible = true
            return
        }

        let model = RoomCorrectionModel(vm: vm)
        let view = RoomCorrectionView(model: model).environmentObject(vm)

        // Configured at creation rather than after the fact: the main window
        // is built this way too, and applying it later would show the default
        // chrome for a frame before it changed.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
            styleMask: [.titled, .closable, .resizable, .miniaturizable,
                        .fullSizeContentView],
            backing: .buffered,
            defer: false)
        window.title = "Room Correction"
        // Content runs the full height of the window so the sidebar's material
        // reaches the top, with the traffic lights floating over it. Matches
        // the main window, which uses SwiftUI's `.hiddenTitleBar` for the same
        // effect.
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentView = NSHostingView(rootView: view)
        window.contentMinSize = NSSize(width: 900, height: 620)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)

        self.window = window
        isVisible = true
    }

    func hide() {
        window?.orderOut(nil)
        isVisible = false
    }
}

extension RoomCorrectionWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        isVisible = false
        // The microphone gain is deliberately not released here. A campaign
        // survives the window being closed, and every level in it is on the
        // same gain only for as long as that gain is held; putting it back now
        // would silently change the scale the remaining positions are measured
        // on. `MicrophoneGain` restores on quit instead.
    }
}

// MARK: - Steps

enum RoomCorrectionStep: Int, CaseIterable, Identifiable {
    case setup
    case levelCheck
    case measurements
    case crossover
    case target
    case results
    case apply

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .setup: return "Setup"
        case .levelCheck: return "Level Check"
        case .measurements: return "Measurements"
        case .crossover: return "Crossover"
        case .target: return "Target"
        case .results: return "Results"
        case .apply: return "Apply & Verify"
        }
    }

    var symbol: String {
        switch self {
        case .setup: return "slider.horizontal.3"
        case .levelCheck: return "waveform.badge.exclamationmark"
        case .measurements: return "dot.radiowaves.left.and.right"
        case .crossover: return "point.topleft.down.to.point.bottomright.curvepath"
        case .target: return "scribble.variable"
        case .results: return "chart.xyaxis.line"
        case .apply: return "checkmark.seal"
        }
    }

    var caption: String {
        switch self {
        case .setup: return "Microphone, channels, plan"
        case .levelCheck: return "Set automatically"
        case .measurements: return "Capture positions"
        case .crossover: return "Where bass is handed over"
        case .target: return "Design the house curve"
        case .results: return "Correction and levels"
        case .apply: return "Write and verify"
        }
    }
}

// MARK: - Model

/// State for one Room Correction session.
///
/// Deliberately separate from `DSPViewModel`: this owns only what the session
/// needs, so opening the window cannot disturb the rest of the app, and closing
/// it discards session state without touching device state.
@MainActor
final class RoomCorrectionModel: ObservableObject {

    @Published var step: RoomCorrectionStep = .setup

    // Devices
    @Published var deviceCatalog: AudioDeviceCatalog
    @Published var microphoneUID: String?
    @Published var microphoneChannel: Int = 0
    @Published var micPermission: MicrophoneAccess.State = MicrophoneAccess.state

    // Calibration
    @Published var calibration: RoomCorrectionCore.Calibration?
    @Published var calibrationName: String?
    @Published var calibrationError: String?

    // What to measure, and therefore what to correct.
    //
    // These are one choice, not two. Host playback can only drive inputs, so
    // measuring a program channel means measuring everything that reproduces
    // it - and the filters belong on that input. Measuring one driver means
    // finding a path that excites it alone, and the filters belong on that
    // output. Splitting them into independent pickers would let a user ask for
    // combinations that cannot exist.
    @Published var mode: MeasurementMode = .inputChannels
    @Published var selectedTargets: Set<Int> = []
    @Published var targetRoles: [Int: RoomCorrectionCore.SpeakerRole] = [:]

    // Plan
    @Published var plannedPositions: Int = 5
    /// Length of a sweep where the room is quiet enough. The level check makes it
    /// longer where it is not.
    var sweepSeconds: Double = 8

    /// Destination gains as they were when the measurement was taken.
    ///
    /// The compensation is relative to the state the room was measured in, not
    /// to whatever the device holds now - which after one apply already
    /// includes a compensation. Reading the live value made every re-apply
    /// compound the last one.
    @Published private(set) var baselineOutputGainDb: [Float] = []
    @Published private(set) var baselineInputPreampDb: [Float] = []

    /// Outputs whose crossover the user wants left on during the sweeps. Its
    /// effect is taken off the measurement afterwards.
    @Published var keepCrossoverOutputs: Set<Int> = []

    /// Outputs the user says drive a tweeter or a midrange driver, which must
    /// never be swept without a high-pass.
    @Published var driverOutputs: Set<Int> = []

    /// What to do about the crossover, or nil for whatever the wizard suggests.
    @Published private(set) var crossoverChoice: CrossoverChoice?

    /// Whether the correction should bring the channels to a common level.
    ///
    /// Off for someone who has already matched levels by ear or with a meter
    /// and does not want their balance touched.
    @Published var matchChannelLevels = true

    /// How much louder than matched the subwoofers should play.
    @Published var subwooferLevelDb = 0.0

    /// Crossover banks the current correction was calculated for. Held so Apply
    /// writes those, whatever has been changed since.
    private var calculatedCrossovers: [Int: ChannelApplyPlan.Crossover] = [:]

    let vm: DSPViewModel

    /// Owns the level check, so its findings survive stepping away and back.
    let levelCheck: LevelCheckController

    /// Owns the capture run, for the same reason: stepping back to Setup to
    /// change something must not throw away the positions already measured.
    let run: MeasurementRun

    /// Owns the target and the fits derived from it.
    let design = CorrectionDesign()

    /// `catalog` and `levelCheck` are injectable so tests can pass ones that
    /// touch no hardware: every live catalog installs a CoreAudio listener, and
    /// a test that creates several leaves them running.
    init(vm: DSPViewModel,
         catalog: AudioDeviceCatalog = AudioDeviceCatalog(),
         levelCheck: LevelCheckController? = nil,
         run: MeasurementRun? = nil) {
        self.vm = vm
        self.deviceCatalog = catalog
        self.levelCheck = levelCheck ?? LevelCheckController()
        self.run = run ?? MeasurementRun(session: MeasurementSession(
            capture: HALCaptureBackend(),
            playback: HALPlaybackBackend(),
            preparation: DSPiDevicePreparation(vm: vm, journal: MeasurementStateJournal())))
        mode = suggestedMode
        // Default to everything measurable: the common case is "correct what I
        // have", and unticking is easier than hunting for what is usable.
        selectedTargets = Set(routing.plan(for: mode).targets.map(\.index))
    }

    /// Re-pick targets when the mode changes: indices mean different things
    /// in each mode, so carrying a selection across would silently select
    /// the wrong channels.
    func modeChanged() {
        selectedTargets = Set(plan.targets.map(\.index))
        // These are about particular outputs, and an index names something else
        // in the other mode.
        keepCrossoverOutputs = []
        driverOutputs = []
        targetRoles = [:]
        crossoverChoice = nil
        levelCheck.reset()
    }

    func targetsChanged() {
        keepCrossoverOutputs.formIntersection(selectedTargets)
    }

    // MARK: Routing

    var routing: RoutingValidator { RoutingValidator(viewModel: vm) }

    var isDeviceConnected: Bool { vm.selectedDevice != nil }

    var plan: RoutingPlan { routing.plan(for: mode) }

    /// Name of a target in the current mode.
    var targetName: (Int) -> String {
        { [self] index in
            mode == .inputChannels ? inputName(index) : speakerName(index)
        }
    }

    var speakerName: (Int) -> String {
        { [vm] index in
            let channel = vm.eqChannel(forOutput: index)
            let name = vm.channelNames[channel] ?? ""
            return name.isEmpty ? "Output \(index + 1)" : name
        }
    }

    var inputName: (Int) -> String {
        { [vm] index in
            let name = vm.channelNames[index] ?? ""
            return name.isEmpty ? "Input \(index + 1)" : name
        }
    }

    /// Records the pre-measurement gains, once per run.
    ///
    /// Taken before the first sweep, which is the state the correction is
    /// calculated against. Re-taking it later would capture a device that has
    /// already been corrected.
    func captureGainBaselineIfNeeded() {
        guard baselineOutputGainDb.isEmpty, baselineInputPreampDb.isEmpty else { return }
        baselineOutputGainDb = vm.outputGainDB
        baselineInputPreampDb = vm.preampDB
    }

    /// Forgets the baseline, so a fresh measurement captures a fresh one.
    func clearGainBaseline() {
        baselineOutputGainDb = []
        baselineInputPreampDb = []
    }

    /// The gain a channel had before measuring, falling back to the live value
    /// for a project opened without a measurement of its own.
    func baselineOutputGain(_ output: Int) -> Float {
        baselineOutputGainDb.indices.contains(output)
            ? baselineOutputGainDb[output]
            : (vm.outputGainDB.indices.contains(output) ? vm.outputGainDB[output] : 0)
    }

    func baselineInputPreamp(_ channel: Int) -> Float {
        baselineInputPreampDb.indices.contains(channel)
            ? baselineInputPreampDb[channel]
            : (vm.preampDB.indices.contains(channel) ? vm.preampDB[channel] : 0)
    }

    // MARK: Crossovers

    /// Which steps this session has. A crossover is only a question when each
    /// output is measured on its own and there is something to cross over to.
    var steps: [RoomCorrectionStep] {
        RoomCorrectionStep.allCases.filter { $0 != .crossover || hasCrossoverStep }
    }

    var hasCrossoverStep: Bool {
        mode == .outputChannels
            && (!selectedSubwoofers.isEmpty || !crossoverDisclosures.isEmpty)
    }

    var selectedSubwoofers: [Int] {
        selectedTargets.filter { targetRoles[$0] == .subwoofer }.sorted()
    }

    var selectedSpeakers: [Int] {
        selectedTargets.filter { targetRoles[$0] != .subwoofer }.sorted()
    }

    /// The crossover an output is running now.
    func liveCrossover(_ output: Int) -> [FilterParams] {
        vm.xoverData[vm.eqChannel(forOutput: output)] ?? []
    }

    /// Whether this output's crossover may never be switched off.
    func isProtected(_ output: Int) -> Bool {
        driverOutputs.contains(output)
            || (targetRoles[output] != .subwoofer
                && CrossoverPlan.protectsADriver(liveCrossover(output)))
    }

    var suggestedMode: MeasurementMode {
        let outputs = 0..<vm.numOutputChannels
        return routing.suggestedMode(hasSeparateDrivers: outputs.contains {
            routing.isOutputUsable($0) && CrossoverPlan.protectsADriver(liveCrossover($0))
        })
    }

    /// Crossovers on the selected outputs.
    ///
    /// Output mode only.  Input mode measures the system as configured, so
    /// there the crossovers are part of what is being corrected.
    var crossoverDisclosures: [CrossoverDisclosure] {
        guard mode == .outputChannels else { return [] }
        let banks = Dictionary(uniqueKeysWithValues: selectedTargets.map {
            ($0, liveCrossover($0))
        })
        return RoutingValidator.crossoverDisclosures(forOutputs: Array(selectedTargets),
                                                     crossoverBands: banks)
    }

    /// Outputs measured with their crossover switched off.
    var bypassedForMeasurement: Set<Int> {
        Set(crossoverDisclosures.map(\.outputIndex)
            .filter { !keepCrossoverOutputs.contains($0) && !isProtected($0) })
    }

    /// Outputs a new crossover can be written to: speakers that share an input
    /// with a subwoofer, and those subwoofers. Taking the bass off a speaker
    /// whose signal reaches no subwoofer would simply lose it.
    var crossoverOutputs: [Int] {
        guard mode == .outputChannels else { return [] }
        let subFeeds = Set(selectedSubwoofers.flatMap(routing.inputsFeeding))
        let speakers = selectedSpeakers.filter {
            !isProtected($0) && !subFeeds.isDisjoint(with: routing.inputsFeeding($0))
        }
        let speakerFeeds = Set(speakers.flatMap(routing.inputsFeeding))
        let subs = selectedSubwoofers.filter {
            !speakerFeeds.isDisjoint(with: routing.inputsFeeding($0))
        }
        return (speakers + subs).sorted()
    }

    /// From where the measured speakers and subwoofers actually play well.
    var crossoverSuggestion: CrossoverPlan.Suggestion? {
        let outputs = crossoverOutputs
        let frequencies = run.session.grid.frequencies
        let speakers = outputs.filter { targetRoles[$0] != .subwoofer }
        let subs = outputs.filter { targetRoles[$0] == .subwoofer }
        let measured = speakers.compactMap { average($0) }
        let bass = subs.compactMap { average($0) }
        guard measured.count == speakers.count, bass.count == subs.count else { return nil }
        return CrossoverPlan.suggest(
            speakers: zip(speakers, measured).map { ($1, sweptFrom($0)) },
            subwoofers: bass, frequencies: frequencies)
    }

    /// What will be used: the user's pick, or a crossover that is already
    /// complete, or the suggestion.
    var plannedCrossover: CrossoverChoice {
        if let crossoverChoice { return crossoverChoice }
        let outputs = crossoverOutputs
        let isComplete = outputs.allSatisfy { output in
            let bands = liveCrossover(output)
            return targetRoles[output] == .subwoofer
                ? CrossoverPlan.lowPassHz(bands) != nil
                : CrossoverPlan.highPassHz(bands) != nil
        }
        guard !outputs.isEmpty, !isComplete, let suggestion = crossoverSuggestion else {
            return .keep
        }
        return .set(hz: suggestion.hz)
    }

    func setCrossover(_ choice: CrossoverChoice) {
        guard choice != crossoverChoice else { return }
        crossoverChoice = choice
        design.markStale()
    }

    /// The crossover bank an output will play through once this is applied.
    func plannedCrossoverBank(_ output: Int) -> [FilterParams] {
        let live = liveCrossover(output)
        guard case .set(let hz) = plannedCrossover, crossoverOutputs.contains(output)
        else { return live }
        return CrossoverPlan.replacing(live, lowPass: targetRoles[output] == .subwoofer,
                                       hz: hz) ?? live
    }

    // MARK: Measured so far

    private var usablePositions: [MeasurementSession.Position] {
        run.positions.filter(\.enabled)
    }

    private func measurements(of speaker: Int) -> [MeasurementSession.SpeakerMeasurement] {
        usablePositions.flatMap(\.measurements).filter {
            $0.speakerIndex == speaker && $0.verdict.isUsable
                && $0.magnitudesDb.count == run.session.grid.pointCount
        }
    }

    /// Plain power average, for judging a speaker's range before any fit.
    private func average(_ speaker: Int) -> [Double]? {
        let all = measurements(of: speaker).map(\.magnitudesDb)
        guard let first = all.first else { return nil }
        return first.indices.map { index in
            10 * log10(all.reduce(0) { $0 + pow(10, $1[index] / 10) } / Double(all.count))
        }
    }

    private func sweptFrom(_ speaker: Int) -> Double {
        measurements(of: speaker).map(\.sweptFromHz).max() ?? 0
    }

    /// Where a channel plays and was measured, once its crossover is on.
    func correctedRange(_ speaker: Int) -> ClosedRange<Double> {
        var ranges: [ClosedRange<Double>] = [max(10, sweptFrom(speaker))...24000]
        if mode == .outputChannels {
            ranges.append(CrossoverPlan.correctedRange(plannedCrossoverBank(speaker)))
            // Through a crossover that stayed on, only what it let through was
            // measured, whatever replaces it.
            if !bypassedForMeasurement.contains(speaker) {
                ranges.append(CrossoverPlan.recoverableRange(liveCrossover(speaker)))
            }
        }
        if targetRoles[speaker] == .subwoofer, let measured = average(speaker),
           let bass = CrossoverPlan.subwooferRange(
               measured, frequencies: run.session.grid.frequencies) {
            ranges.append(bass)
        }
        // In order of importance, each applied only if it leaves something.
        return ranges.dropFirst().reduce(ranges[0]) {
            ChannelLevels.intersection([$0, $1]) ?? $0
        }
    }

    /// Channels far enough below the rest that their volume is worth turning up.
    /// Known from the first position, while starting again is still cheap.
    ///
    /// Speakers are compared as measured. What the filters will cost has to be
    /// estimated for a subwoofer, since that decides whether it can keep up.
    var quietChannels: [ChannelLevels.QuietSpeaker] {
        guard matchChannelLevels else { return [] }
        let frequencies = run.session.grid.frequencies
        let shape = design.previewTargetCurve()
        let channels = selectedTargets.sorted().compactMap { speaker in
            average(speaker).map {
                levelled(speaker, measuredDb: $0,
                         correctionDb: [Double](repeating: 0, count: $0.count),
                         limits: [correctedRange(speaker)], frequencies: frequencies)
            }
        }
        func quiet(_ channels: [LevelledChannel]) -> [ChannelLevels.QuietSpeaker] {
            ChannelLevels(channels: channels, shapeDb: shape, frequencies: frequencies).quiet
        }
        let corrected = channels.map { $0.flattened(to: shape, frequencies: frequencies) }
        return quiet(channels.filter { !$0.isSubwoofer })
            + quiet(corrected).filter { targetRoles[$0.speakerIndex] == .subwoofer }
    }

    // MARK: Levels

    func livePreamp(_ input: Int) -> Float {
        vm.preampDB.indices.contains(input) ? vm.preampDB[input] : 0
    }

    private func liveOutputGain(_ output: Int) -> Float {
        vm.outputGainDB.indices.contains(output) ? vm.outputGainDB[output] : 0
    }

    private func matrixGain(_ input: Int, _ output: Int) -> Float {
        vm.matrixGain.indices.contains(input)
            && vm.matrixGain[input].indices.contains(output)
            ? vm.matrixGain[input][output] : 0
    }

    private func mean(_ values: [Float]) -> Double {
        values.isEmpty ? 0 : Double(values.reduce(0, +)) / Double(values.count)
    }

    /// Digital gain between the program signal and this channel, which the
    /// sweeps went around or had removed.
    ///
    /// Gain on an input that reaches only subwoofers does not count. That is an
    /// LFE channel, which is meant to carry 10 dB more than the others, and
    /// matching must not take it away again.
    func playbackGain(_ speaker: Int) -> Double {
        let isSubwoofer = targetRoles[speaker] == .subwoofer
        switch mode {
        case .inputChannels:
            let lfe = isSubwoofer
                ? mean(routing.outputsFedBy(speaker).map { matrixGain(speaker, $0) }) : 0
            return Double(baselineInputPreamp(speaker)) - lfe
        case .outputChannels:
            var feeds = routing.inputsFeeding(speaker)
            if isSubwoofer {
                let shared = Set(selectedSpeakers.flatMap(routing.inputsFeeding))
                feeds = feeds.filter(shared.contains)
            }
            return Double(baselineOutputGain(speaker))
                + mean(feeds.map { livePreamp($0) + matrixGain($0, speaker) })
        }
    }

    /// A channel as level matching sees it, usable where every limit allows.
    private func levelled(_ speaker: Int, measuredDb: [Double], correctionDb: [Double],
                          limits: [ClosedRange<Double>],
                          frequencies: [Double]) -> LevelledChannel {
        let isSubwoofer = targetRoles[speaker] == .subwoofer
        var limits = limits
        if !isSubwoofer, let low = CrossoverPlan.lowLimit(
            measuredDb, frequencies: frequencies, sweptFromHz: sweptFrom(speaker)) {
            limits.append(low...24000)
        }
        return LevelledChannel(
            speakerIndex: speaker,
            isSubwoofer: isSubwoofer,
            measuredDb: measuredDb,
            correctionDb: correctionDb,
            usableHz: ChannelLevels.intersection(limits) ?? limits[0],
            playbackGainDb: playbackGain(speaker),
            feeds: mode == .outputChannels
                ? Set(routing.inputsFeeding(speaker)) : [speaker])
    }

    /// The gains that bring the given channels to one level, or keep the
    /// balance they had when matching is switched off.
    func levels(for channels: [Int]) -> ChannelLevels {
        ChannelLevels(
            channels: channels.map { speaker in
                levelled(speaker,
                         measuredDb: design.curve(.powerAverage, channel: speaker),
                         correctionDb: design.curve(.correction, channel: speaker),
                         limits: [design.correctedRanges[speaker] ?? 10...24000]
                             + (targetRoles[speaker] == .subwoofer ? []
                                : [design.nativeRange(channel: speaker)].compactMap { $0 }),
                         frequencies: design.grid.frequencies)
            },
            shapeDb: design.previewTargetCurve(),
            frequencies: design.grid.frequencies,
            subwooferOffsetDb: subwooferLevelDb,
            matching: matchChannelLevels)
    }

    // MARK: Calculating and applying

    func calculate() {
        let channels = selectedTargets.sorted()
        design.recompute(from: run.session,
                         channels: channels,
                         sampleRateHz: sampleRateHz,
                         platform: RoomCorrectionCore.Platform(platformName: vm.platformName),
                         ranges: Dictionary(uniqueKeysWithValues: channels.map {
                             ($0, correctedRange($0))
                         }))
        calculatedCrossovers = [:]
        guard mode == .outputChannels else { return }
        for output in crossoverOutputs {
            calculatedCrossovers[output] = .init(channel: vm.eqChannel(forOutput: output),
                                                 bands: plannedCrossoverBank(output))
        }
    }

    /// The crossover that will be written, or nil when it is already there.
    func crossoverToWrite(_ output: Int) -> ChannelApplyPlan.Crossover? {
        calculatedCrossovers[output].flatMap {
            $0.bands == liveCrossover(output) ? nil : $0
        }
    }

    func applyPlans(for channels: [Int]) -> [ChannelApplyPlan] {
        design.applyPlans(mode: mode,
                          eqChannel: vm.eqChannel(forOutput:),
                          baselineOutputGainDb: baselineOutputGain,
                          baselinePreampDb: baselineInputPreamp,
                          levels: levels(for: channels),
                          crossover: crossoverToWrite)
    }

    // MARK: Plan

    var sampleRateHz: Double {
        vm.sampleRateHz > 0 ? Double(vm.sampleRateHz) : 48000
    }

    /// A sweep at the level and length the level check settled on.
    func sweep(for speaker: Int,
               role: RoomCorrectionCore.SpeakerRole) throws -> RoomCorrectionCore.SweepSpec {
        let setting = levelCheck.setting(for: speaker) ?? SweepSetting(seconds: sweepSeconds)
        var sweep = try RoomCorrectionCore.SweepSpec(sampleRateHz: sampleRateHz, role: role)
        sweep.durationSeconds = setting.seconds
        sweep.peakLevelDbfs = setting.levelDbfs
        return sweep
    }

    /// What the level check could not settle by itself, for the user to act on.
    func levelProblems(blockingOnly: Bool = false) -> [String] {
        selectedTargets.sorted().compactMap { speaker in
            guard let problem = levelCheck.findings[speaker]?.problem,
                  problem.blocksMeasuring || !blockingOnly else { return nil }
            return problem.explanation(targetName(speaker))
        }
    }

    private func knownNoisyBelowHz(_ speaker: Int) -> Double {
        guard case .noisy(let hz, _) = levelCheck.findings[speaker]?.problem else { return 0 }
        return hz
    }

    /// Where a sweep starts once the high-pass it would play through is off.
    ///
    /// Deep enough to see how the speaker rolls off, but not down to
    /// frequencies the user had been keeping from it: excursion below a small
    /// woofer's or a ported box's range is what damages them.
    func sweepStart(_ output: Int, default start: Double) -> Double {
        guard bypassedForMeasurement.contains(output),
              let corner = CrossoverPlan.highPassHz(liveCrossover(output)) else { return start }
        return max(start, corner / (targetRoles[output] == .subwoofer ? 1.41 : 2))
    }

    /// Turns the setup choices into the sweeps the session will run.
    func speakerPlans() throws -> [MeasurementSession.SpeakerPlan] {
        let validator = routing
        let bypassed = bypassedForMeasurement
        let frequencies = run.session.grid.frequencies

        return try selectedTargets.sorted().map { index in
            let role = targetRoles[index] ?? .fullRange
            var sweep = try sweep(for: index, role: role)
            var plan: MeasurementSession.SpeakerPlan

            switch mode {
            case .inputChannels:
                // The channel is measured exactly as it plays, crossovers and
                // all, so there is nothing to force.
                let gain = Double(livePreamp(index))
                plan = MeasurementSession.SpeakerPlan(
                    speakerIndex: index,
                    playbackChannel: index,
                    sweep: sweep,
                    role: role,
                    compensationDb: frequencies.map { _ in gain })
            case .outputChannels:
                let path = validator.forcedPath(forOutput: index,
                                                bypassCrossovers: bypassed.contains(index))
                sweep.startHz = sweepStart(index, default: sweep.startHz)
                let gain = Double(livePreamp(path.driveInput) + liveOutputGain(index))
                let crossover = bypassed.contains(index)
                    ? frequencies.map { _ in 0 }
                    : CrossoverPlan.responseDb(liveCrossover(index), frequencies: frequencies)
                plan = MeasurementSession.SpeakerPlan(
                    speakerIndex: index,
                    playbackChannel: path.driveInput,
                    sweep: sweep,
                    role: role,
                    forcedPath: path,
                    compensationDb: crossover.map { $0 + gain })
            }
            plan.knownNoisyBelowHz = knownNoisyBelowHz(index)
            plan.playsFromHz = levelCheck.findings[index]?.playsFromHz ?? 0
            return plan
        }
    }

    // MARK: Microphone

    var microphone: AudioDeviceInfo? {
        guard let microphoneUID else { return nil }
        return deviceCatalog.device(uid: microphoneUID)
    }

    /// The DSPi as CoreAudio sees it.
    ///
    /// Matched by name rather than assumed: the session plays through whatever
    /// output device actually is the DSPi, and picking the wrong one would
    /// measure someone's built-in speakers.
    var playbackDevice: AudioDeviceInfo? {
        deviceCatalog.outputDevices.first { $0.name.localizedCaseInsensitiveContains("dspi") }
    }

    func requestMicrophoneAccess() {
        Task { micPermission = await MicrophoneAccess.request() }
    }

    func loadCalibration(from url: URL) {
        do {
            calibration = try RoomCorrectionCore.Calibration(contentsOf: url)
            calibrationName = url.lastPathComponent
            calibrationError = nil
        } catch {
            calibration = nil
            calibrationName = nil
            calibrationError = error.localizedDescription
        }
    }

    func clearCalibration() {
        calibration = nil
        calibrationName = nil
        calibrationError = nil
    }

    // MARK: Readiness

    /// Why the session cannot start yet, in the order worth fixing.
    var blockers: [String] {
        var reasons: [String] = []
        if vm.selectedDevice == nil {
            reasons.append("No DSPi is connected.")
        }
        if !micPermission.canRecord, let explanation = micPermission.explanation {
            reasons.append(explanation)
        }
        if microphone == nil {
            reasons.append("Choose a microphone.")
        }
        if playbackDevice == nil {
            reasons.append("The DSPi is not available as an audio output device.")
        }
        if selectedTargets.isEmpty {
            reasons.append(mode == .inputChannels
                           ? "Select at least one input channel to measure."
                           : "Select at least one speaker to measure.")
        }
        return reasons + unsafeSweeps
    }

    /// Drivers a sweep could destroy. Refused rather than warned about, and
    /// checked again before anything plays, since the steps can be skipped.
    var unsafeSweeps: [String] {
        guard mode == .outputChannels else { return [] }
        return driverOutputs.intersection(selectedTargets).sorted()
            .filter { CrossoverPlan.highPassHz(liveCrossover($0)) == nil }
            .map {
                "\(speakerName($0)) is a tweeter or midrange driver with no high-pass "
                    + "crossover. Add one first, or the sweep could damage it."
            }
    }

    var canContinue: Bool { blockers.isEmpty }

    /// Time the plan will take, so nobody discovers it partway through.
    ///
    /// Nine outputs at twenty-one positions is 189 sweeps: a very different
    /// proposition from a five-position stereo session, and the user should be
    /// told which one they have chosen.
    var estimatedMinutes: Double {
        // Each with its gap, analysis and settling.
        let perPosition = selectedTargets.reduce(0.0) {
            $0 + (levelCheck.setting(for: $1)?.seconds ?? sweepSeconds) + 2.5
        }
        let perPositionMove = 25.0
        let seconds = Double(plannedPositions) * (perPosition + perPositionMove)
        return seconds / 60.0
    }
}

// MARK: - Root view

struct RoomCorrectionView: View {
    @ObservedObject var model: RoomCorrectionModel

    var body: some View {
        HStack(spacing: 0) {
            stepList
            Divider()
                .ignoresSafeArea()
            content
        }
        .frame(minWidth: 900, minHeight: 620)
    }

    // The step list is persistent rather than a wizard's hidden breadcrumb, so
    // the user can always see where they are and go back without losing work.
    //
    // A stack over a sidebar-material backing rather than a sidebar-styled
    // List. The main window uses a List because it has a long, changing set of
    // channels; a handful of steps gain nothing from one, and a List renders
    // nothing at all in an offscreen NSHostingView, which would cost the whole
    // sidebar its render-test coverage.
    private var stepList: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("ROOM CORRECTION")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
                // Matches the row content's leading edge below, so the header
                // and the step icons line up on one margin.
                .padding(.horizontal, 14)
                // Small: the safe area already holds the content clear of the
                // title bar, so anything more here reads as a blank gap.
                .padding(.top, 10)
                .padding(.bottom, 10)

            ForEach(model.steps) { step in
                stepRow(step)
            }

            Spacer()
            estimatedTime
        }
        .frame(width: 230)
        // The material ignores the safe area while the content above respects
        // it, so the translucency runs the full height of the window with the
        // traffic lights floating over it, rather than stopping at the title
        // bar and leaving a solid band across the top.
        .background(SidebarMaterial().ignoresSafeArea())
    }

    @ViewBuilder
    private var estimatedTime: some View {
        if model.estimatedMinutes > 0 {
            VStack(alignment: .leading, spacing: 2) {
                Text("ESTIMATED TIME")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                Text(durationText)
                    .font(.system(size: 12, weight: .medium))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }

    private var durationText: String {
        let minutes = model.estimatedMinutes
        if minutes < 1 { return "under a minute" }
        if minutes < 90 { return "about \(Int(minutes.rounded())) min" }
        return String(format: "about %.1f hours", minutes / 60)
    }

    private func stepRow(_ step: RoomCorrectionStep) -> some View {
        let isCurrent = model.step == step
        return Button {
            model.step = step
        } label: {
            HStack(spacing: 10) {
                Image(systemName: step.symbol)
                    .frame(width: 18)
                    .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(step.title)
                        .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                    Text(step.caption)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isCurrent ? Color.accentColor.opacity(0.13) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
    }

    @ViewBuilder
    private var content: some View {
        switch model.step {
        case .setup:
            RoomCorrectionSetupView(model: model)
        case .levelCheck:
            RoomCorrectionLevelCheckView(model: model)
        case .measurements:
            RoomCorrectionMeasurementsView(model: model)
        case .crossover:
            RoomCorrectionCrossoverView(model: model)
        case .target:
            RoomCorrectionTargetView(model: model)
        case .results:
            RoomCorrectionResultsView(model: model)
        case .apply:
            RoomCorrectionApplyView(model: model)
        }
    }

    }

// MARK: - Setup

struct RoomCorrectionSetupView: View {
    @ObservedObject var model: RoomCorrectionModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    deviceSection
                    Divider()
                    microphoneSection
                    Divider()
                    calibrationSection
                    Divider()
                    targetSection
                    if !model.crossoverDisclosures.isEmpty {
                        Divider()
                        crossoverSection
                    }
                    Divider()
                    planSection
                }
                .padding(22)
            }
            Divider()
            footer
        }
    }

    // MARK: Sections

    private var deviceSection: some View {
        formSection("DEVICE") {
            if let device = model.vm.selectedDevice {
                labelled("Connected", "\(device.serial.isEmpty ? "DSPi" : device.serial)")
                labelled("Platform", model.vm.platformName)
                labelled("Sample rate",
                         model.vm.sampleRateHz > 0
                            ? "\(model.vm.sampleRateHz) Hz"
                            : "unknown")
            } else {
                warning("No DSPi is connected.")
            }

            if let playback = model.playbackDevice {
                // Stated as fact, not as something to change here: the
                // configured CoreAudio mode is the user's deliberate choice.
                labelled("Audio output", "\(playback.name) - \(playback.outputChannels) ch "
                                         + "at \(Int(playback.nominalSampleRate)) Hz")
            } else {
                warning("The DSPi is not available as an audio output device. "
                        + "Room correction plays its sweeps through it.")
            }
        }
    }

    private var microphoneSection: some View {
        formSection("MICROPHONE") {
            if !model.micPermission.canRecord {
                VStack(alignment: .leading, spacing: 8) {
                    if let explanation = model.micPermission.explanation {
                        warning(explanation)
                    }
                    HStack(spacing: 8) {
                        if model.micPermission == .notDetermined {
                            Button("Allow Microphone Access") { model.requestMicrophoneAccess() }
                        }
                        if model.micPermission.offersSystemSettings,
                           let url = MicrophoneAccess.systemSettingsURL {
                            Button("Open System Settings") { NSWorkspace.shared.open(url) }
                        }
                    }
                }
            }

            HStack {
                Text("Input device")
                    .frame(width: 130, alignment: .leading)
                Picker("", selection: Binding(
                    get: { model.microphoneUID ?? "" },
                    set: { model.microphoneUID = $0.isEmpty ? nil : $0 })) {
                    Text("Choose...").tag("")
                    ForEach(model.deviceCatalog.inputDevices) { device in
                        Text("\(device.name) (\(device.inputChannels) ch)").tag(device.uid)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 340)
                Button {
                    model.deviceCatalog.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Rescan audio devices")
                Spacer()
            }

            if let microphone = model.microphone, microphone.inputChannels > 1 {
                HStack {
                    Text("Channel")
                        .frame(width: 130, alignment: .leading)
                    Picker("", selection: $model.microphoneChannel) {
                        ForEach(0..<microphone.inputChannels, id: \.self) { index in
                            Text("Channel \(index + 1)").tag(index)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 180)
                    Spacer()
                }
            }
        }
    }

    private var calibrationSection: some View {
        formSection("MICROPHONE CALIBRATION") {
            HStack {
                Text("Calibration file")
                    .frame(width: 130, alignment: .leading)
                Button("Choose...") { chooseCalibration() }
                if model.calibration != nil {
                    Button("Clear") { model.clearCalibration() }
                }
                Text(model.calibrationName ?? "None loaded")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            if let error = model.calibrationError {
                warning(error)
            }

            if let calibration = model.calibration {
                let range = String(format: "%.0f Hz to %.0f Hz",
                                   calibration.minHz, calibration.maxHz)
                labelled("Coverage", "\(calibration.pointCount) points, \(range)")
                if !calibration.covers(minHz: 20, maxHz: 20000) {
                    note("Outside this range the last known value is held rather than "
                         + "extrapolated, so the correction is less certain at the extremes.")
                }
                ForEach(calibration.warnings, id: \.self) { warningText in
                    note(warningText)
                }
            } else {
                note("Without a calibration file the measured tonal balance is only as "
                     + "accurate as the microphone. Relative low-frequency correction is "
                     + "still useful.")
            }
        }
    }

    private var targetSection: some View {
        let plan = model.plan
        return formSection(model.mode == .inputChannels ? "INPUT CHANNELS TO MEASURE"
                                                   : "SPEAKERS TO MEASURE") {
            Picker("", selection: $model.mode) {
                ForEach(MeasurementMode.allCases, id: \.self) { option in
                    Text(option.displayName).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 320)
            .onChange(of: model.mode) { _, _ in model.modeChanged() }
            // The captures so far are filed under this mode's channel numbers.
            .disabled(!model.run.positions.isEmpty)

            if !model.run.positions.isEmpty {
                note("Discard the measurements to change this, the speaker types or the "
                     + "crossovers.")
            }

            Text(model.mode.summary)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !model.isDeviceConnected {
                note("Connect a DSPi to choose what to measure.")
            }

            let count = model.mode == .inputChannels
                ? model.vm.numMatrixInputs
                : model.vm.numOutputChannels

            ForEach(0..<count, id: \.self) { index in
                let target = plan.target(at: index)
                let obstacle = plan.obstacle(at: index)
                let disabled = target == nil || !model.isDeviceConnected

                HStack(spacing: 10) {
                    Toggle(isOn: Binding(
                        get: { model.selectedTargets.contains(index) },
                        set: { isOn in
                            if isOn { model.selectedTargets.insert(index) }
                            else { model.selectedTargets.remove(index) }
                            model.targetsChanged()
                        })) {
                        Text(model.targetName(index))
                            .frame(width: 130, alignment: .leading)
                    }
                    .disabled(disabled)

                    Picker("", selection: kindBinding(index)) {
                        ForEach(OutputKind.allCases.filter {
                            $0 != .driver || model.mode == .outputChannels
                        }, id: \.self) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 160)
                    // The type decided how far the sweep went.
                    .disabled(disabled || !model.run.positions.isEmpty)

                    // Mapping a correction to the wrong channel is a silent
                    // failure, and this is the cheap defence against it.
                    if model.mode == .outputChannels {
                        Button("Identify") { model.vm.identifyOutput(index) }
                            .disabled(disabled)
                    }

                    if let target, model.mode == .inputChannels, target.excitedOutputs.count > 1 {
                        // Naming the drivers makes bass management visible
                        // rather than something the user has to infer.
                        Text("plays through "
                             + target.excitedOutputs.map(model.speakerName).joined(separator: ", "))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    } else if let obstacle, model.isDeviceConnected {
                        Text(obstacle.describe(outputName: model.speakerName,
                                               inputName: model.inputName))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                }
            }

            ForEach(Array(plan.warnings.enumerated()), id: \.offset) { _, warningItem in
                note(warningItem.describe(outputName: model.speakerName,
                                          inputName: model.inputName))
            }

            note("Room correction replaces all ten PEQ bands on each "
                 + (model.mode == .inputChannels ? "input" : "output")
                 + " it writes to. The original bands are restored unless you apply "
                 + "the result."
                 + (model.mode == .inputChannels
                    ? " Crossovers are never touched."
                    : " Crossovers are off only while measuring, and are put back "
                      + "afterwards."))

            if !model.selectedSubwoofers.isEmpty {
                note("If the subwoofer has its own low-pass filter, turn it off or up as "
                     + "far as it goes. Set its volume a little louder than you want, since "
                     + "it is turned down to match the speakers. Then leave it alone until "
                     + "you have finished.")
            }
        }
    }

    /// What an output feeds, in the terms a user would answer in.
    private enum OutputKind: CaseIterable {
        case fullRange, bassLimited, subwoofer, driver

        var title: String {
            switch self {
            case .fullRange: return "Full range"
            case .bassLimited: return "Bass limited"
            case .subwoofer: return "Subwoofer"
            case .driver: return "Tweeter or midrange"
            }
        }
    }

    private func kindBinding(_ index: Int) -> Binding<OutputKind> {
        Binding(
            get: {
                if model.driverOutputs.contains(index) { return .driver }
                switch model.targetRoles[index] ?? .fullRange {
                case .fullRange: return .fullRange
                case .bassLimited: return .bassLimited
                case .subwoofer: return .subwoofer
                }
            },
            set: { kind in
                if kind == .driver { model.driverOutputs.insert(index) }
                else { model.driverOutputs.remove(index) }
                switch kind {
                case .fullRange: model.targetRoles[index] = .fullRange
                case .bassLimited, .driver: model.targetRoles[index] = .bassLimited
                case .subwoofer: model.targetRoles[index] = .subwoofer
                }
            })
    }

    /// Which crossovers come off for the sweeps.
    ///
    /// Off is the default: each speaker is then corrected as it is, and the
    /// crossover goes on top with an effect that is known exactly. One that
    /// protects a tweeter or midrange driver stays on and offers no choice.
    private var crossoverSection: some View {
        formSection("CROSSOVERS ON THE SPEAKERS YOU SELECTED") {
            note("Switched off while measuring, so each speaker is corrected over "
                 + "everything it can play. You choose the crossover once that is known.")

            ForEach(model.crossoverDisclosures) { disclosure in
                let output = disclosure.outputIndex
                let isProtected = model.isProtected(output)
                let isKept = model.keepCrossoverOutputs.contains(output)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 10) {
                        Text(model.speakerName(output))
                            .frame(width: 130, alignment: .leading)
                        Text(disclosure.description)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(width: 210, alignment: .leading)
                        if isProtected {
                            Label("Stays on to protect this driver",
                                  systemImage: "lock.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        } else {
                            Picker("", selection: Binding(
                                get: { isKept },
                                set: { keep in
                                    if keep { model.keepCrossoverOutputs.insert(output) }
                                    else { model.keepCrossoverOutputs.remove(output) }
                                })) {
                                Text("Turn it off").tag(false)
                                Text("Keep it on").tag(true)
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .frame(width: 190)
                            // It has to go on describing what was measured.
                            .disabled(!model.run.positions.isEmpty)
                        }
                        Spacer()
                    }
                    .font(.system(size: 12))

                    if !isProtected, !isKept,
                       let caution = disclosure.bypassCaution(
                           sweepStartHz: model.sweepStart(
                               output,
                               default: model.targetRoles[output] == .subwoofer ? 5 : 10)) {
                        note(caution)
                            .padding(.leading, 140)
                    }
                }
            }
        }
    }

    private var planSection: some View {
        formSection("MEASUREMENT PLAN") {
            HStack {
                Text("Positions")
                    .frame(width: 130, alignment: .leading)
                Picker("", selection: $model.plannedPositions) {
                    Text("Quick (3)").tag(3)
                    Text("Recommended (5)").tag(5)
                    Text("Wide (9)").tag(9)
                    Text("Thorough (13)").tag(13)
                    Text("Maximum (21)").tag(21)
                }
                .labelsHidden()
                .frame(width: 200)
                Spacer()
            }
            note("You can stop after any completed position.")
        }
    }

    private var footer: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(model.blockers, id: \.self) { blocker in
                    Label(blocker, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            Button("Continue to Level Check") { model.step = .levelCheck }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canContinue)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
    }

    // MARK: Helpers

    private func formSection<Content: View>(_ title: String,
                                            @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Fixed label column so stacked rows line up regardless of content length.
    private func labelled(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .frame(width: 130, alignment: .leading)
            Text(value)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .font(.system(size: 12))
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 11))
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func chooseCalibration() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = []
        panel.allowedFileTypes = ["txt", "cal", "csv"]
        panel.message = "Choose a microphone calibration file"
        if panel.runModal() == .OK, let url = panel.url {
            model.loadCalibration(from: url)
        }
    }
}

/// The system sidebar material, blended with what is behind the window.
///
/// SwiftUI's `.regularMaterial` blends with the window's own content, so it
/// reads as a flat grey panel. Real sidebar translucency - the desktop showing
/// faintly through - needs `NSVisualEffectView` with behind-window blending,
/// which is what the system's own sidebars use.
private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        // Dims with the window, as every other sidebar on the system does.
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
