import Combine
import Foundation

/// Drives a `MeasurementSession` through a series of microphone positions.
///
/// The session knows how to capture and analyse; this knows when to begin, when
/// there is enough, and what to do when a capture fails. Those are the
/// decisions a user experiences, and they are kept out of the view so they can
/// be tested without a room.
@MainActor
final class MeasurementRun: ObservableObject {

    @Published private(set) var isRunning = false
    @Published private(set) var errorMessage: String?
    /// The measurements so far cannot be added to, so far as the run can tell.
    @Published private(set) var needsFreshStart = false
    @Published private(set) var currentPositionName: String?
    @Published private(set) var speakersInPosition = 0
    @Published private(set) var speakersDone = 0

    /// Editable before each capture, so a position can be named as it is taken
    /// rather than renamed afterwards from memory.
    @Published var nextPositionName = ""
    @Published var nextPositionWeight = 3.0

    let session: MeasurementSession

    /// True once `begin` has run, so the device is only prepared once per run
    /// rather than per position.
    private var started = false

    /// True from before the device is prepared until it has been put back. The
    /// device stays prepared between positions, so this outlasts `isRunning`.
    @Published private(set) var holdsDevice = false

    /// What is running, so that leaving can wait for it to stop.
    private var running: Task<Void, Never>?

    /// Called when what a correction would be calculated from has changed.
    var measurementsChanged: () -> Void = {}

    /// The microphone everything captured so far was measured with.
    private var measuredWith: String?

    private var sessionChanges: AnyCancellable?

    init(session: MeasurementSession) {
        self.session = session
        // The positions live on the session, which is a separate observable
        // object. Without this the view - which observes the run - never learns
        // that a capture finished, and the captured list simply never appears.
        sessionChanges = session.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    var positions: [MeasurementSession.Position] { session.positions }

    /// Positions that contribute to the fit.
    ///
    /// A position with no usable measurement in it is not progress, however
    /// long it took, so counting it would tell the user they are further along
    /// than they are.
    var usablePositionCount: Int {
        positions.filter { $0.enabled && $0.measurements.contains { $0.verdict.isUsable } }
            .count
    }

    var positionProgress: Double {
        guard speakersInPosition > 0 else { return 0 }
        return Double(speakersDone) / Double(speakersInPosition)
    }

    /// How far through the plan, and whether that is enough.
    var readiness: Readiness { Readiness(captured: usablePositionCount) }

    struct Readiness {
        let captured: Int

        /// Below three the spatial average is barely an average: two positions
        /// cannot tell a room mode from a measurement artefact, because there
        /// is nothing to disagree with.
        var isEnough: Bool { captured >= 3 }

        var summary: String {
            switch captured {
            case 0:
                return "Nothing captured yet. The first position should be where you "
                     + "actually sit."
            case 1:
                return "One position describes one point in the room. At least three "
                     + "are needed before a correction can tell a room mode from a "
                     + "measurement artefact."
            case 2:
                return "Two positions. Measure at least one more before correcting."
            case 3...4:
                return "Enough to correct with. More positions will make the result "
                     + "less sensitive to exactly where the microphone sat."
            default:
                return "A solid set. You can keep going, or stop here - there is no "
                     + "penalty for stopping early."
            }
        }
    }

    func activityDescription(targetName: (Int) -> String) -> String {
        switch session.state {
        case .preparingDevice: return "Preparing the device."
        case .restoringDevice: return "Restoring your settings."
        case .checkingLevel(let speaker):
            return "Setting the level for \(targetName(speaker))."
        case .capturing(_, let speaker): return "Sweeping \(targetName(speaker))."
        case .analyzing(_, let speaker): return "Analysing \(targetName(speaker))."
        default: return "Working."
        }
    }

    // MARK: - Capturing

    func canCapture(model: RoomCorrectionModel) -> Bool {
        !isRunning
            // Not while the device is still being put back from the last time.
            && (started || !holdsDevice)
            && model.microphone != nil
            && model.playbackDevice != nil
            && !model.selectedTargets.isEmpty
            && model.unsafeSweeps.isEmpty
    }

    func capture(model: RoomCorrectionModel) {
        guard canCapture(model: model),
              let microphone = model.microphone,
              let playbackDevice = model.playbackDevice else { return }

        let name = nextPositionName.trimmingCharacters(in: .whitespaces)
        let positionName = name.isEmpty ? "Position \(positions.count + 1)" : name
        let weight = nextPositionWeight

        start { await self.run(model: model,
                               microphone: microphone,
                               playbackDevice: playbackDevice,
                               name: positionName,
                               weight: weight) }
    }

    private func start(_ work: @escaping () async -> Void) {
        isRunning = true
        errorMessage = nil
        needsFreshStart = false
        session.clearCancellation()
        running = Task {
            await work()
            isRunning = false
        }
    }

    /// Find a level for every selected channel, then hand the device back.
    func checkLevels(model: RoomCorrectionModel) {
        guard canCapture(model: model),
              let microphone = model.microphone,
              let playbackDevice = model.playbackDevice else { return }

        start { [self] in
            if let problem = model.levelCheck.chainProblem(
                before: microphone, hasMeasurements: !positions.isEmpty) {
                errorMessage = problem
                needsFreshStart = true
                return
            }
            do {
                try await prepare(model: model)
                try await findLevels(for: model.speakerPlans(), model: model,
                                     microphone: microphone, playbackDevice: playbackDevice)
            } catch MeasurementSession.SessionError.cancelled {
                // Stopped on request, which needs no explaining.
            } catch {
                errorMessage = error.localizedDescription
            }
            await release()
            // Gains can still be changed before the first position is measured.
            if positions.isEmpty { model.clearGainBaseline() }
        }
    }

    private func findLevels(for plans: [MeasurementSession.SpeakerPlan],
                            model: RoomCorrectionModel,
                            microphone: AudioDeviceInfo,
                            playbackDevice: AudioDeviceInfo) async throws {
        try await model.levelCheck.check(plans, microphone: microphone,
                                         usualSeconds: model.sweepSeconds) { plan in
            try await self.session.trial(plan, microphone: microphone,
                                         microphoneChannel: model.microphoneChannel,
                                         playbackDevice: playbackDevice)
        }
    }

    private func run(model: RoomCorrectionModel,
                     microphone: AudioDeviceInfo,
                     playbackDevice: AudioDeviceInfo,
                     name: String,
                     weight: Double) async {
        currentPositionName = name
        defer { currentPositionName = nil }

        if let problem = model.levelCheck.chainProblem(
            before: microphone, hasMeasurements: !positions.isEmpty) {
            errorMessage = problem
            needsFreshStart = true
            return
        }
        if positions.isEmpty { measuredWith = microphone.uid }
        guard measuredWith == nil || measuredWith == microphone.uid else {
            errorMessage = "The positions so far were measured with a different "
                + "microphone. Choose it again, or discard them and start again."
            needsFreshStart = true
            return
        }

        do {
            var plans = try model.speakerPlans()
            speakersInPosition = plans.count
            speakersDone = 0

            // Prepared once for the whole run, not per position: preparing
            // again would re-snapshot a device that is already modified, and
            // the snapshot is what the user gets back at the end.
            try await prepare(model: model)

            // Whatever the level check has not covered, because it was skipped or
            // a channel was added since, is covered now.
            let unchecked = model.levelCheck.unchecked(plans.map(\.speakerIndex),
                                                       microphone: microphone)
            if !unchecked.isEmpty {
                try await findLevels(for: plans.filter { unchecked.contains($0.speakerIndex) },
                                     model: model, microphone: microphone,
                                     playbackDevice: playbackDevice)
                let problems = model.levelProblems(blockingOnly: true)
                guard problems.isEmpty else {
                    errorMessage = problems.joined(separator: "\n")
                    return
                }
                plans = try model.speakerPlans()
            }

            let position = try await session.measurePosition(name: name,
                                                             weight: weight,
                                                             plans: plans,
                                                             microphone: microphone,
                                                             microphoneChannel: model.microphoneChannel,
                                                             playbackDevice: playbackDevice,
                                                             calibration: model.calibration)
            if let problem = model.levelCheck.chainProblem(after: microphone) {
                session.removePosition(at: positions.count - 1)
                errorMessage = problem
                return
            }
            for measurement in position.measurements where measurement.verdict.isUsable {
                if let setting = measurement.setting {
                    model.levelCheck.adopt(
                        setting,
                        lostBelowHz: measurement.quality.noiseMargin?.reliableFromHz(),
                        for: measurement.speakerIndex)
                }
            }
            speakersDone = speakersInPosition
            measurementsChanged()
            nextPositionName = ""
            // The first position is the listening seat; the rest are not, and
            // defaulting every one to the highest weight would quietly bias the
            // fit toward wherever the user happened to stand.
            nextPositionWeight = 2.0
        } catch MeasurementSession.SessionError.cancelled {
            // Stopped on request, which needs no explaining.
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func prepare(model: RoomCorrectionModel) async throws {
        guard !started else { return }
        // Before the device is touched: this is the gain structure the
        // correction will be calculated against. One left from positions that
        // have all been removed describes nothing.
        if positions.isEmpty { model.clearGainBaseline() }
        model.captureGainBaselineIfNeeded()
        holdsDevice = true
        do {
            try await session.begin(mode: model.mode,
                                    correctedChannels: Array(model.selectedTargets))
        } catch {
            holdsDevice = false
            throw error
        }
        started = true
    }

    /// Throws away everything measured, for a user who has just changed
    /// something that makes it wrong - an amplifier's gain, usually.
    func startAgain(model: RoomCorrectionModel) async {
        guard !isRunning else { return }
        await finish()
        session.removeAllPositions()
        measurementsChanged()
        measuredWith = nil
        model.clearGainBaseline()
        model.levelCheck.chainGuard.stop()
        errorMessage = nil
        needsFreshStart = false
        nextPositionName = ""
        nextPositionWeight = 3.0
    }

    func retry(_ failure: MeasurementSession.SpeakerMeasurement,
               in positionIndex: Int,
               model: RoomCorrectionModel) {
        guard canCapture(model: model),
              let microphone = model.microphone,
              let playbackDevice = model.playbackDevice,
              let plan = try? model.speakerPlans()
                  .first(where: { $0.speakerIndex == failure.speakerIndex })
        else { return }

        if let problem = model.levelCheck.chainProblem(before: microphone,
                                                       hasMeasurements: true) {
            errorMessage = problem
            needsFreshStart = true
            return
        }

        start { [self] in
            do {
                // The device is handed back whenever this step is left, so a
                // retry may be the first thing to need it again.
                try await prepare(model: model)
                try await session.remeasure(speaker: plan,
                                            inPosition: positionIndex,
                                            microphone: microphone,
                                            microphoneChannel: model.microphoneChannel,
                                            playbackDevice: playbackDevice,
                                            calibration: model.calibration)
                if let problem = model.levelCheck.chainProblem(after: microphone) {
                    session.removePosition(at: positionIndex)
                    errorMessage = problem
                }
                measurementsChanged()
            } catch MeasurementSession.SessionError.cancelled {
                // Stopped on request, which needs no explaining.
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func cancel() {
        session.cancel()
    }

    /// End the run and give the device back.
    ///
    /// Stops a sweep first and waits for it: one that went on would be measured
    /// through the user's own processing and kept as if it were good.
    ///
    /// Idempotent, so the view can call it on the way out without having to
    /// know whether the run ever started.
    func finish() async {
        if isRunning {
            cancel()
            await running?.value
        }
        await release()
    }

    private func release() async {
        guard started else { return }
        started = false
        await session.end()
        // Unless a new run took it over meanwhile.
        holdsDevice = started
    }

    // MARK: - Position management

    func setPosition(_ index: Int, enabled: Bool) {
        session.setPosition(index, enabled: enabled)
        measurementsChanged()
    }

    // MARK: - Tests

    /// Part-way through or stopped, which cannot be reached without a microphone.
    func stub(isRunning: Bool, error: String? = nil, needsFreshStart: Bool = false) {
        self.isRunning = isRunning
        errorMessage = error
        self.needsFreshStart = needsFreshStart
    }
}
