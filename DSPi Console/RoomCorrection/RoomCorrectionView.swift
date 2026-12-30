import AppKit
import Combine
import SwiftUI

// MARK: - Window

/// Room Correction lives in its own window, like the other tools, but is
/// larger and resizable: the graph is the workspace here rather than an
/// illustration beside the controls, so a fixed narrow column would defeat it.
final class RoomCorrectionWindowController: NSObject, ObservableObject {
    private var window: NSWindow?
    private var model: RoomCorrectionModel?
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
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 820),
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
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentMinSize = NSSize(width: 900, height: 620)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)

        self.window = window
        self.model = model
        isVisible = true
    }

    func hide() {
        window?.orderOut(nil)
        isVisible = false
        handDeviceBack()
    }

    /// The window is kept, so its steps are never told that it has gone.
    private func handDeviceBack() {
        guard let model else { return }
        Task { @MainActor in await model.stopUsingDevice() }
    }
}

extension RoomCorrectionWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        isVisible = false
        handDeviceBack()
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

    /// The channel every graph shows. One choice for the whole window, so
    /// moving between steps follows the same speaker.
    @Published var focusedChannel: Int?

    /// Asked over whichever step it was pressed on.
    @Published var confirmsStartingAgain = false

    /// Set by a calculation, and cleared by the graph that shows its result
    /// arriving.
    var hasUnseenCorrection = false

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

    /// Owns what has been written to the device and measured afterwards.
    let applyRun = RoomCorrectionApplyRun()

    private var watching: Set<AnyCancellable> = []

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
        watchForChanges()
        self.run.measurementsChanged = { [weak self] in self?.measurementsChanged() }
    }

    /// A correction is only as current as the positions it came from.
    private func measurementsChanged() {
        if run.positions.isEmpty { discardCorrection() } else { design.markStale() }
    }

    /// Stops whatever is playing and puts the device back. The positions stay.
    func stopUsingDevice() async {
        if applyRun.verifyState.isBusy { applyRun.stopVerifying(self) }
        await run.finish()
    }

    private func discardCorrection() {
        design.discardFits()
        calculatedCrossovers = [:]
        applyRun.correctionDiscarded()
    }

    /// The steps read the device and the audio hardware through this model, so
    /// what they show has to follow when either changes. Only what they show:
    /// the view model also publishes meters many times a second.
    private func watchForChanges() {
        func changes<T: Equatable>(_ publisher: Published<T>.Publisher) -> AnyPublisher<Void, Never> {
            publisher.removeDuplicates().dropFirst().map { _ in }.eraseToAnyPublisher()
        }
        Publishers.MergeMany([
            changes(vm.$selectedDevice), changes(vm.telemetry.$sampleRateHz), changes(vm.$platformName),
            changes(vm.$channelNames), changes(vm.$matrixRouting), changes(vm.$outputEnabled),
            changes(vm.$activeInputChannels), changes(vm.upmix.$profiles), changes(vm.$xoverData),
            changes(vm.$channelData), changes(vm.$outputGainDB), changes(vm.$preampDB),
            changes(vm.$channelLinks), changes(vm.$hasUnsavedChanges),
            deviceCatalog.objectWillChange.map { _ in }.eraseToAnyPublisher(),
        ])
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in self?.objectWillChange.send() }
        .store(in: &watching)

        // Permission is granted in System Settings, which says nothing back.
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self, micPermission != MicrophoneAccess.state else { return }
                micPermission = MicrophoneAccess.state
            }
            .store(in: &watching)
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
        focusedChannel = nil
        levelCheck.reset()
        clearGainBaseline()
        discardCorrection()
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

    /// The colour this channel has everywhere else in the app.
    func channelColor(_ index: Int) -> Color {
        mode == .outputChannels ? ChannelPalette.output(index) : ChannelPalette.input(index)
    }

    /// The focused channel if it is one of these, else the first of them.
    func shownChannel(of channels: [Int]) -> Int? {
        channels.first { $0 == focusedChannel } ?? channels.first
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
        baselineOutputGainDb = vm.outputGainDB.indices.map(uncorrectedOutputGain)
        baselineInputPreampDb = vm.preampDB.indices.map(uncorrectedPreamp)
    }

    /// Forgets the baseline, so a fresh measurement captures a fresh one.
    func clearGainBaseline() {
        baselineOutputGainDb = []
        baselineInputPreampDb = []
    }

    /// The live gain without the cut an applied correction made to it. Starting
    /// from the live value would take that cut a second time.
    private func uncorrectedOutputGain(_ output: Int) -> Float {
        applyRun.gainBeforeCorrection(.outputGain(output: output), on: vm)
            ?? liveOutputGain(output)
    }

    private func uncorrectedPreamp(_ channel: Int) -> Float {
        applyRun.gainBeforeCorrection(.inputPreamp(channel: channel), on: vm)
            ?? livePreamp(channel)
    }

    /// The gain a channel had before measuring, falling back to what it has now
    /// for a project opened without a measurement of its own.
    func baselineOutputGain(_ output: Int) -> Float {
        baselineOutputGainDb.indices.contains(output)
            ? baselineOutputGainDb[output]
            : uncorrectedOutputGain(output)
    }

    func baselineInputPreamp(_ channel: Int) -> Float {
        baselineInputPreampDb.indices.contains(channel)
            ? baselineInputPreampDb[channel]
            : uncorrectedPreamp(channel)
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
    func average(_ speaker: Int) -> [Double]? {
        let all = measurements(of: speaker).map(\.magnitudesDb)
        guard let first = all.first else { return nil }
        return first.indices.map { index in
            10 * log10(all.reduce(0) { $0 + pow(10, $1[index] / 10) } / Double(all.count))
        }
    }

    /// Mean of a curve over the part of its range a channel really plays, with
    /// `reference` taken off it first.
    ///
    /// Everything within 10 dB of the middle for a speaker, which leaves out its
    /// roll-off. A subwoofer rolls off over most of the axis, so its middle says
    /// nothing and the loudest part is used instead.
    static func drawnLevel(_ curve: [Double], above reference: [Double]? = nil) -> Double {
        guard let top = curve.max() else { return 0 }
        let middle = curve.sorted()[curve.count / 2]
        let floor = top - middle > 30 ? top - 15 : middle - 10
        let used = curve.indices.filter { curve[$0] > floor }
        return used.reduce(0) { $0 + curve[$1] - (reference?[$1] ?? 0) }
            / Double(max(used.count, 1))
    }

    /// The level that is 0 dB on every graph, so a curve sits at the same height
    /// whichever step it is seen on, and a quiet channel looks quiet.
    ///
    /// The typical speaker, or the typical subwoofer where there is nothing
    /// else. Raised in 5 dB steps if something is loud enough to leave the top.
    var graphZeroDb: Double {
        let averages = selectedTargets.sorted().compactMap { speaker in
            average(speaker).map { (speaker, $0) }
        }
        let speakers = averages.filter { targetRoles[$0.0] != .subwoofer }
        let levels = (speakers.isEmpty ? averages : speakers).map { Self.drawnLevel($1) }.sorted()
        guard !levels.isEmpty else { return 0 }
        let zero = levels[levels.count / 2]
        let top = averages.flatMap(\.1).max() ?? zero
        let excess = top - zero - (FrequencyPlotScale.cea2034HalfRangeDb - 1)
        return zero + max(0, (excess / 5).rounded(.up) * 5)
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
        // Once the crossovers are settled, since they are part of the plans.
        defer { applyRun.calculationChanged(self) }
        calculatedCrossovers = [:]
        guard mode == .outputChannels else { return }
        for output in crossoverOutputs {
            calculatedCrossovers[output] = .init(channel: vm.eqChannel(forOutput: output),
                                                 bands: plannedCrossoverBank(output))
        }
    }

    /// The same, letting the window say so first: the fit holds the main thread.
    func calculateShowingProgress() async {
        design.willRecompute()
        try? await Task.sleep(for: .milliseconds(50))
        calculate()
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
        vm.telemetry.sampleRateHz > 0 ? Double(vm.telemetry.sampleRateHz) : 48000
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

    // MARK: Starting again

    /// One position is a minute's work. More than that is worth asking about.
    func startAgain() {
        if run.positions.count > 1 { confirmsStartingAgain = true } else { discardMeasurements() }
    }

    func discardMeasurements() {
        Task { await run.startAgain(model: self) }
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
        // Without a DSPi this follows from the first reason, and is not another
        // thing to fix.
        if playbackDevice == nil, vm.selectedDevice != nil {
            reasons.append("The DSPi is not available as an audio output device.")
        }
        if selectedTargets.isEmpty {
            reasons.append(mode == .inputChannels
                           ? "Select at least one input channel to measure."
                           : "Select at least one speaker to measure.")
        }
        // Setup explains why on the channel's own row.
        return reasons + unsafeOutputs.map {
            "\(speakerName($0)) needs a high-pass crossover first."
        }
    }

    /// Drivers a sweep could destroy. Refused rather than warned about, and
    /// checked again before anything plays, since the steps can be skipped.
    var unsafeOutputs: [Int] {
        guard mode == .outputChannels else { return [] }
        return driverOutputs.intersection(selectedTargets).sorted()
            .filter { CrossoverPlan.highPassHz(liveCrossover($0)) == nil }
    }

    func unsafeExplanation(_ output: Int) -> String {
        "\(speakerName(output)) is a tweeter or midrange driver with no high-pass crossover. "
            + "Add one first, or the sweep could damage it."
    }

    var unsafeSweeps: [String] { unsafeOutputs.map(unsafeExplanation) }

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
            RoomCorrectionStepRail(model: model)
            Rectangle()
                .fill(Color.primary.opacity(0.10))
                .frame(width: 1)
                .ignoresSafeArea()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // The heading runs level with the traffic lights.
                .ignoresSafeArea(edges: .top)
        }
        .frame(minWidth: 900, minHeight: 620)
        .confirmationDialog("Discard all \(model.run.positions.count) positions?",
                            isPresented: $model.confirmsStartingAgain) {
            Button("Discard", role: .destructive) { model.discardMeasurements() }
        } message: {
            Text("They cannot be brought back.")
        }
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
